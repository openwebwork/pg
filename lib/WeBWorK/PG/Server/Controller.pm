package WeBWorK::PG::Server::Controller;
use Mojo::Base 'Mojolicious::Controller', -signatures;

=head1 NAME

WeBWorK::PG::Server::Controller - Request handlers for WeBWorK::PG::Server

=head1 DESCRIPTION

See L<WeBWorK::PG::Server> for the request format.

=cut

use Digest::SHA qw(hmac_sha256_hex);
use Encode      qw(encode_utf8);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json false true);
use Mojo::Util qw(b64_decode b64_encode md5_sum secure_compare xml_escape);

use WeBWorK::PG;
use WeBWorK::PG::IO;

# Form fields that are never passed to PG.  The request sets the seed and the display mode, and the others enable
# debugging output, identify a webwork2 user, or let deprecated macros reseed the problem.
my %DISCARDED_INPUTS = map { $_ => 1 } qw(
	problemSeed displayMode effectiveUser user key
	showPGInfo showAnsHashInfo showAnsGroupInfo showResourceInfo
	_reseed pg_persistent_data
);

# The options a request may set, the values allowed for each, and their defaults.  For public requests, the allow
# settings of the collection limit the numeric options.
my %OPTIONS = (
	displayMode        => { valid => qr/^(?:MathJax|plainText)$/,                  default => 'MathJax' },
	showHints          => { valid => qr/^[01]$/,                                   default => 0 },
	showSolutions      => { valid => qr/^[01]$/,                                   default => 0 },
	forceScaffoldsOpen => { valid => qr/^[01]$/,                                   default => 0 },
	showCorrectAnswers => { valid => qr/^[012]$/,                                  default => 0 },
	language           => { valid => qr/^[a-zA-Z]{2,3}(?:[-_][a-zA-Z0-9]{2,8})?$/, default => 'en' },
);

# The PG options for each action, given the request options.  These override the defaults in pg_options.
my %ACTIONS = (
	view    => sub ($option) { (processAnswers => 0, showFeedback => 0) },
	preview => sub ($option) { () },
	check   => sub ($option) { (showAttemptResults => 1, showCorrectAnswers => $option->{showCorrectAnswers}) },

	# This combination of options makes PG show only the correct answers.  See the showCorrectAnswers option in
	# WeBWorK::PG.  webwork2 uses the same combination for the WWcorrectAnsOnly parameter of render_rpc.
	correctAnswersOnly => sub ($option) { (
		answersAvailable        => 1,
		showCorrectAnswers      => 2,
		forceShowAttemptResults => 1,
		forceScaffoldsOpen      => 1,
		showAttemptAnswers      => 0,
		showAttemptPreviews     => 0,
		showMessages            => 0,
	) },
);

# The output formats, named after the corresponding webwork2 render_rpc outputformat values.
#   html:         The output is HTML, with assets, results, and persistent data.
#   page:         The output is a complete page with the problem in a form.
#   answers:      Which answer hash values the format uses: 'feedback' (the score and message, for the check action)
#                 or 'all' (which includes the correct answers).
#   shows_answers: The output always includes the correct answers.
#   display_mode: The display mode the format requires.  The format only supports the view and correctAnswersOnly
#                 actions, and the answers are processed without showing feedback.
#   zip:          The output is a zip file, which needs Archive::Zip.
my %FORMATS = (
	simple => { html    => 1,     page          => 1 },
	json   => { html    => 1,     page          => 1 },
	raw    => { html    => 1,     answers       => 'feedback' },
	ptx    => { answers => 'all', shows_answers => 1,     display_mode => 'PTX' },
	tex    => { answers => 'all', display_mode  => 'tex', zip          => 1 },
);

# The values of a render result that are used when rendering fails before they are set.
my %EMPTY_RESULT = (
	body_text        => '',
	head_text        => '',
	errors           => '',
	warnings         => '',
	result           => {},
	textdirection    => '',
	flags            => {},
	css              => [],
	js               => [],
	persistence_json => '{}',
);

# Return true if the connection comes from an allowed address.  Otherwise respond with 403.  This uses the address of
# the connection itself, which is the proxy when there is one, and not an address from an X-Forwarded-For header.
sub address_allowed ($c) {
	my $allowed = $c->app->allowed_addresses;
	return 1 unless $allowed;

	my $address = $c->tx->original_remote_address // '';
	$address =~ s/^::ffff:(\d+\.\d+\.\d+\.\d+)$/$1/;
	return 1 if $allowed->{$address};

	$c->app->log->warn("Refused a connection from $address.");
	$c->render(text => 'Forbidden', status => 403);
	return 0;
}

# Return 1 if the request has the shared secret, 0 if it has no Authorization header, and undef if it has a wrong one.
sub trusted ($c) {
	my $header = $c->req->headers->authorization;
	return 0 unless defined $header;
	my ($token) = $header =~ /^Bearer\s+(\S+)$/;
	return defined $token && secure_compare($token, $c->config->{secret}) ? 1 : undef;
}

sub error ($c, $status, $message) {
	return $c->render(json => { error => $message }, status => $status);
}

# Add the CORS response headers for a browser on an origin that may use some public collection.  Whether it may use the
# collection in the request is checked once the collection is known.  The headers are added to error responses too, so
# that javascript on the page can read the error.  Return true if the headers were added.
sub add_cors_headers ($c) {
	my $origin  = $c->req->headers->origin;
	my $origins = $c->app->cors_origins;
	return 0 unless defined $origin && ($origins->{'*'} || $origins->{$origin});

	my $headers = $c->res->headers;
	$headers->access_control_allow_origin($origin);
	$headers->append(Vary => 'Origin');
	# Let the page read the name of the tex format's zip file.
	$headers->header('Access-Control-Expose-Headers' => 'Content-Disposition');
	return 1;
}

# Answer a CORS preflight request for /render.
sub preflight ($c) {
	if ($c->add_cors_headers) {
		my $headers = $c->res->headers;
		$headers->header('Access-Control-Allow-Methods' => 'POST');
		$headers->header('Access-Control-Allow-Headers' => 'Content-Type');
		$headers->header('Access-Control-Max-Age'       => 86400);
	}
	return $c->rendered(204);
}

# Return true if the client address has made too many public requests in the current time window.  The counts are kept
# separately by each worker process of the server, and are discarded when the window ends.  The address is the
# browser's address if the server is started with reverse proxy support.
sub rate_limited ($c) {
	my $limit = $c->config->{rate_limit} // {};
	return 0 unless $limit->{requests} && $limit->{seconds};

	my $state  = $c->app->rate_limits;
	my $window = int(time / $limit->{seconds});
	@$state{qw(window counts)} = ($window, {}) unless ($state->{window} // -1) == $window;

	return ++$state->{counts}{ $c->tx->remote_address // '' } > $limit->{requests};
}

# Split a relative path into its components.  Return an empty list if any component is empty, hidden, or a parent
# directory.
sub path_parts ($path) {
	my @parts = split m{/}, $path, -1;
	return if !@parts || grep { $_ eq '' || /^\./ } @parts;
	return @parts;
}

# Serve a file from a static directory.  Files in the temporary directory may be symbolic links that PG created to the
# files a problem uses (images, data files).
sub static_file ($c) {
	my @parts = path_parts($c->stash('file'));
	return $c->reply->not_found unless @parts;

	my $file = $c->stash('directory')->child(@parts);
	return $c->reply->not_found unless -f $file && -r $file;

	my $headers = $c->res->headers;
	$headers->header('X-Content-Type-Options' => 'nosniff');
	$headers->access_control_allow_origin('*') if %{ $c->app->cors_origins };
	$headers->cache_control('public, max-age=3600');
	return $c->reply->file($file);
}

# Validate the problem path and return it relative to the collection directory, or undef if it is not acceptable.
sub problem_path ($c, $collection, $source_file_path) {
	return unless defined $source_file_path && !ref $source_file_path && $source_file_path =~ /\.pg$/;

	my @parts = path_parts($source_file_path);
	return unless @parts;

	my $file = $collection->{directory}->child(@parts);
	return unless -f $file && -r $file;

	# Resolve symbolic links, and make sure the file is still inside the collection directory.
	return unless WeBWorK::PG::IO::path_is_subdir($file->realpath->to_string, $collection->{directory}->to_string);

	return join('/', @parts);
}

# Return the request options with defaults filled in and, for public requests, limited by the collection, or an error
# message.
sub request_options ($c, $options, $collection, $trusted) {
	return (undef, 'options must be an object.') unless ref $options eq 'HASH';
	for (keys %$options) {
		return (undef, "Unknown option $_.") unless $OPTIONS{$_};
		return (undef, "Invalid value for option $_.")
			unless defined $options->{$_} && !ref $options->{$_} && $options->{$_} =~ $OPTIONS{$_}{valid};
	}

	my %option = ((map { $_ => $OPTIONS{$_}{default} } keys %OPTIONS), %$options);
	unless ($trusted) {
		my $allow = $collection->{allow};
		$option{$_} = $allow->{$_} for grep { $option{$_} > $allow->{$_} } keys %$allow;
	}

	return \%option;
}

# Return a hash of the form fields to pass to PG, or an error message.
sub problem_inputs ($c, $inputs) {
	return (undef, 'inputs must be an object.') unless ref $inputs eq 'HASH';
	return (undef, 'Too many inputs.') if keys %$inputs > $c->config->{max_inputs};

	my %clean;
	for my $name (keys %$inputs) {
		return (undef, "Invalid input name: $name") unless $name =~ /^[\w.:\-]{1,128}$/;
		next if $DISCARDED_INPUTS{$name};

		my $value = $inputs->{$name};
		if (ref $value eq 'ARRAY') {
			return (undef, "Invalid value for input $name.") if grep { !defined $_ || ref $_ } @$value;
			$clean{$name} = [@$value];
		} elsif (defined $value && !ref $value) {
			$clean{$name} = "$value";
		} else {
			return (undef, "Invalid value for input $name.");
		}
	}

	return \%clean;
}

# Persistent problem data is sent to the browser and returned with the next submission.  It is signed with the server
# secret, and the signature includes the collection, problem, and seed, so it cannot be altered or moved to another
# problem.
sub persistence_signature ($c, $id, $payload) {
	return hmac_sha256_hex(join("\0", 'pg_persistent_data', @$id, $payload), $c->config->{secret});
}

sub sign_persistent_data ($c, $id, $json) {
	my $payload = b64_encode($json, '');
	return "$payload." . $c->persistence_signature($id, $payload);
}

sub verify_persistent_data ($c, $id, $signed) {
	return {} unless defined $signed && !ref $signed && $signed =~ /^([A-Za-z0-9+\/=]*)\.([0-9a-f]{64})$/;
	my ($payload, $signature) = ($1, $2);

	unless (secure_compare($signature, $c->persistence_signature($id, $payload))) {
		$c->app->log->warn("Discarded persistent data with an invalid signature for $id->[0]:$id->[1].");
		return {};
	}

	my $data = eval { decode_json(b64_decode($payload)) };
	return ref $data eq 'HASH' ? $data : {};
}

sub render_problem ($c) {
	my $app = $c->app;
	$c->add_cors_headers;

	my $trusted = $c->trusted;
	return $c->error(401, 'Invalid Authorization header.') unless defined $trusted;

	my $request = $c->req->json;
	return $c->error(400, 'The request body must be a JSON object.') unless ref $request eq 'HASH';

	my $collection_name = $request->{collection};
	my $collection = defined $collection_name && !ref $collection_name ? $app->collections->{$collection_name} : undef;
	return $c->error(400, 'Unknown collection.') unless $collection;

	unless ($trusted) {
		return $c->error(401, 'This collection is not public.') unless $collection->{public};

		my $origin = $c->req->headers->origin;
		return $c->error(403, 'This site may not use this collection.')
			if defined $origin && !grep { $_ eq '*' || $_ eq $origin } @{ $collection->{origins} };

		return $c->error(429, 'Too many requests.  Try again later.') if $c->rate_limited;
	}

	return $c->error(503, 'The server is busy.') if $app->active_renders >= $c->config->{max_concurrent_renders};

	my $problem = $c->problem_path($collection, $request->{sourceFilePath});
	unless (defined $problem) {
		$app->log->info('Refused a request for the problem "'
				. ($request->{sourceFilePath} // '')
				. qq{", which is not a problem file in the collection $collection->{name} ($collection->{directory}).});
		return $c->error(400, 'sourceFilePath is not a problem file in the collection.');
	}

	my $seed = $request->{problemSeed};
	return $c->error(400, 'problemSeed must be a positive integer.')
		unless defined $seed && !ref $seed && $seed =~ /^[1-9]\d{0,8}$/;

	my $format_name = $request->{format} // 'simple';
	my $format      = !ref $format_name && $FORMATS{$format_name};
	return $c->error(400, 'format must be one of ' . join(', ', sort keys %FORMATS) . '.') unless $format;
	return $c->error(501, "The $format_name format needs the Archive::Zip perl module, which is not installed.")
		if $format->{zip} && !$app->have_zip;

	my $form_action = $request->{formAction} // '';
	return $c->error(400, 'formAction must be a string.') if ref $form_action;

	my ($option, $option_error) = $c->request_options($request->{options} // {}, $collection, $trusted);
	return $c->error(400, $option_error) unless $option;

	my ($inputs, $input_error) = $c->problem_inputs($request->{inputs} // {});
	return $c->error(400, $input_error) unless $inputs;

	my $action = $request->{action}
		// (exists $inputs->{submitAnswers} ? 'check' : exists $inputs->{previewAnswers} ? 'preview' : 'view');
	return $c->error(400, 'action must be one of ' . join(', ', sort keys %ACTIONS) . '.')
		if ref $action || !$ACTIONS{$action};
	return $c->error(400, "The $format_name format supports only the view and correctAnswersOnly actions.")
		if $format->{display_mode} && $action ne 'view' && $action ne 'correctAnswersOnly';
	unless ($trusted || $collection->{allow}{showCorrectAnswers}) {
		return $c->error(403, 'Showing correct answers is not allowed for this collection.')
			if $action eq 'correctAnswersOnly';
		return $c->error(403,
			"The $format_name format includes the correct answers, which this collection does not allow.")
			if $format->{shows_answers};
	}
	$option->{displayMode} = $format->{display_mode} if $format->{display_mode};

	my $id         = [ $collection->{name}, $problem, $seed ];
	my %pg_options = (
		sourceFilePath     => $problem,
		templateDirectory  => $collection->{directory}->to_string . '/',
		permittedReadDir   => $app->permitted_read_dir,
		problemSeed        => $seed,
		problemUUID        => md5_sum(join(':', @$id)),
		displayMode        => $option->{displayMode},
		language           => $option->{language},
		showHints          => $option->{showHints},
		showSolutions      => $option->{showSolutions},
		forceScaffoldsOpen => $option->{forceScaffoldsOpen},
		answersAvailable   => $option->{showCorrectAnswers} ? 1 : 0,
		isInstructor       => 0,
		debuggingOptions   => {},
		inputs_ref         => $inputs,
		PERSISTENCE_HASH   => $c->verify_persistent_data($id, $request->{inputs}{pg_persistent_data}),
		macrosPath         => $app->macros_path,
		htmlURL            => "$collection->{public_url}" . $app->html_url . '/',
		tempURL            => "$collection->{public_url}" . $app->temp_url . '/',
		localHelpURL       => "$collection->{public_url}" . $app->help_url . '/',

		processAnswers      => 1,
		showFeedback        => 1,
		showAttemptAnswers  => 1,
		showAttemptPreviews => 1,
		showAttemptResults  => 0,
		showMessages        => 1,
		showCorrectAnswers  => 0,

		$ACTIONS{$action}->($option),
		$format->{display_mode} ? (processAnswers => 1, showFeedback => 0) : (),
	);

	# Errors and warnings are returned to trusted requests, and to public requests for collections that show them.
	my $show_errors = $trusted || $collection->{show_errors};
	my %args        = (
		format      => $format_name,
		id          => $id,
		action      => $action,
		option      => $option,
		public_url  => $collection->{public_url},
		form_action => $form_action,
		show_errors => $show_errors,
		maketext    => $app->maketext($option->{language}),
	);

	$c->inactivity_timeout($WeBWorK::PG::TIMEOUT + 5);
	$app->active_renders($app->active_renders + 1);

	return Mojo::IOLoop->subprocess->run_p(sub { return render_in_subprocess(\%pg_options, %args) })->catch(sub ($err) {
		return { render_failed => 1, errors => "$err" };
	})->then(sub ($ret) {
		$ret = { %EMPTY_RESULT, %$ret };
		$app->log->error("Errors rendering $collection->{name}:$problem (seed $seed): $ret->{errors}")
			if $ret->{errors};
		$app->log->warn("Warnings rendering $collection->{name}:$problem (seed $seed): $ret->{warnings}")
			if $ret->{warnings};
		@$ret{qw(errors warnings)} = ('', '') unless $show_errors;

		my $method = "output_$format_name";
		$c->$method(%args, ret => $ret, show_errors_in_page => $collection->{show_errors});
	})->catch(sub ($err) {
		$app->log->error("Unable to respond to the render request for $collection->{name}:$problem: $err");
		$c->error(500, 'Internal server error') unless $c->res->code;
	})->finally(sub { $app->active_renders($app->active_renders - 1) });
}

# Render the problem, and return what the format needs.  This runs in a forked process, which is required to reuse the
# cached Safe compartment set up by WeBWorK::PG::Translator, and which isolates the server from the problem code.  The
# return value is serialized back to the server process, so it contains only unblessed data.
sub render_in_subprocess ($pg_options, %args) {
	my $format = $FORMATS{ $args{format} };
	my $pg     = WeBWorK::PG->new(%$pg_options);
	my $flags  = $pg->{flags} // {};
	my $pgcore = ref $pg->{pgcore} eq 'PGcore' ? $pg->{pgcore} : undef;

	my $ret = {
		body_text => $pg->{body_text} // '',
		errors    => $pg->{errors}    // '',
		warnings  => join('', $pg->{warnings} // '', map {"$_\n"} @{ $pgcore ? $pgcore->get_warning_messages : [] }),
		render_failed => $pgcore && !$flags->{error_flag} ? 0 : 1,
	};

	if ($format->{html}) {
		$ret->{head_text}     = $pg->{head_text} // '';
		$ret->{result}        = { map { $_ => $pg->{result}{$_} } qw(score summary msg) };
		$ret->{textdirection} = $flags->{textdirection} // '';
		$ret->{flags} =
			{ map { $_ => $flags->{$_} // 0 } qw(showPartialCorrectAnswers hintExists solutionExists error_flag) };
		$ret->{css} = [ map { { file => $_->{file}, external => $_->{external} } } @{ $flags->{extra_css_files} } ];
		$ret->{js}  = [
			map { {
				file       => $_->{file},
				external   => $_->{external},
				attributes => { %{ $_->{attributes} // {} } }
			} } @{ $flags->{extra_js_files} }
		];
		$ret->{persistence_json} = $pgcore ? encode_json($pgcore->{PERSISTENCE_HASH} // {}) : '{}';
	}

	my $answers = $format->{answers} // '';
	if ($answers eq 'all') {
		for my $name (keys %{ $pg->{answers} }) {
			my $answer = $pg->{answers}{$name};
			$ret->{answers}{$name} = { map { $_ => $answer->{$_} } grep { !ref $answer->{$_} } keys %$answer };
		}
	} elsif ($answers eq 'feedback' && $args{action} eq 'check') {
		$ret->{answers} = {
			map {
				$_ => { score => $pg->{answers}{$_}{score}, ans_message => $pg->{answers}{$_}{ans_message} // '' }
				}
				keys %{ $pg->{answers} }
		};
	}

	if ($format->{zip}) {
		$ret->{zip} = tex_zip($pg, $ret, %args);
		delete @$ret{qw(body_text answers)};
	}

	$pg->free;
	return $ret;
}

# Return a zip file containing a LaTeX document for the problem, the style files it uses, and the images in the problem.
sub tex_zip ($pg, $ret, %args) {
	my $directories = $WeBWorK::PG::IO::pg_envir->{directories};
	my $name        = $args{id}[1] =~ s{^(?:.*/)?(.*)\.pg$}{$1}r;
	my $zip         = Archive::Zip->new;
	$zip->addDirectory("$name/");

	# Add the image files, and replace their full paths in the TeX with their names in the zip file.
	my $text      = $ret->{body_text};
	my %used      = map { $_ => 1 } qw(hardcopy.tex pg.sty PGML.tex hardcopy-generation-errors.log);
	my $resources = $pg->{pgcore} ? $pg->{pgcore}{PG_alias}{resource_list} // {} : {};
	for my $file (grep { defined && m{^/} && -f } map { $_->{uri} } values %$resources) {
		next
			unless WeBWorK::PG::IO::path_is_subdir($file, $directories->{permitted_read_dir})
			|| WeBWorK::PG::IO::path_is_subdir($file, $directories->{html_temp});
		my $base = $file =~ s{^.*/}{}r;
		my $n    = 1;
		$base = $n++ . "-$base" while $used{$base};
		$used{$base} = 1;
		$text =~ s/\Q$file\E/$base/g;
		$zip->addFile($file, "$name/$base");
	}

	# For the correctAnswersOnly action, list the correct answers after the problem, as webwork2 does.
	my @answer_order = @{ $pg->{flags}{ANSWER_ENTRY_ORDER} // [] };
	if ($args{action} eq 'correctAnswersOnly' && @answer_order) {
		$text .= join(
			'',
			"\n\n\\vspace{\\baselineskip}\\par{\\small{\\it ",
			$args{maketext}->('Correct Answers:'),
			"}\n\\begin{itemize}\n",
			(
				map {
					my $answer = $ret->{answers}{$_} // {};
					"\\item\n\$\\displaystyle "
						. ($answer->{correct_ans_latex_string} || '\\text{' . ($answer->{correct_ans} // '') . '}')
						. "\$\n"
				} @answer_order
			),
			"\\end{itemize}}\\par\n"
		);
	}

	$zip->addString(
		encode_utf8(join("\n",
			'\\batchmode',        '\\documentclass{article}', '\\usepackage{pg}',
			'\\pagestyle{empty}', '\\parindent=0pt',          '\\begin{document}',
			$text,                '\\end{document}',          '')),
		"$name/hardcopy.tex"
	);
	$zip->addFile("$directories->{root}/assets/tex/$_", "$name/$_") for qw(pg.sty PGML.tex);

	my $errors = join('', $ret->{errors}, $ret->{warnings});
	$zip->addString(encode_utf8($errors), "$name/hardcopy-generation-errors.log") if $args{show_errors} && $errors;

	open(my $fh, '>', \my $bytes) or die "Unable to create the zip file: $!";
	binmode $fh;
	$zip->writeToFileHandle($fh) == Archive::Zip::AZ_OK() or die 'Unable to write the zip file.';
	close $fh;

	return $bytes;
}

# Return the opening tag of an element with the given attributes.
sub open_tag ($c, $name, %attributes) {
	return $c->tag($name, %attributes, '') =~ s{</$name>$}{}r;
}

# Data used by the html formats.
sub common ($c, %args) {
	my ($ret, $option) = @args{qw(ret option)};
	my $app = $c->app;
	my $rtl = $ret->{textdirection} eq 'rtl';

	# The URLs of the assets that the problem added, without duplicates.
	my %seen;
	my $asset = sub ($file, $rtl = 0) {
		my $url = $file->{external} ? $file->{file} : $app->asset_url($file->{file}, $args{public_url}, $rtl);
		return $url && !$seen{$url}++ ? { %$file, file => $url, external => $file->{external} ? 1 : 0 } : ();
	};

	my $persistent_data =
		$ret->{persistence_json} ne '{}' ? $c->sign_persistent_data($args{id}, $ret->{persistence_json}) : '';

	return {
		text => $ret->{body_text}
			. ($persistent_data ? $c->hidden_field(pg_persistent_data => $persistent_data) : ''),
		lang            => $option->{language},
		dir             => $rtl ? 'rtl' : 'ltr',
		extra_css_files => [ map { $asset->($_, $rtl) } @{ $ret->{css} } ],
		extra_js_files  => [ map { $asset->($_) } @{ $ret->{js} } ],
		third_party_css => $app->third_party_css,
		third_party_js  =>
			[ @{ $app->third_party_js }, $option->{displayMode} eq 'MathJax' ? $app->mathjax_js : () ],
		persistent_data => $persistent_data,
		resultSummary   => $args{action} eq 'check' && !$ret->{render_failed} && $ret->{result}{summary}
		? $c->tag('h2', class => 'fs-3 mb-2', $args{maketext}->('Results for this submission'))
			. $c->tag('div', role => 'alert', sub { $ret->{result}{summary} })
		: '',
	};
}

# The parts of an HTML page with the problem in a form, as in the webwork2 json format.  The page is the head parts in
# the order of their keys, followed by the body parts in the order of their keys.
sub page_parts ($c, %args) {
	my ($ret, $option, $maketext) = @args{qw(ret option maketext)};
	my $common   = $c->common(%args);
	my %lang_dir = (lang => $common->{lang}, dir => $common->{dir});

	my $error_text = $args{show_errors_in_page} ? join('', $ret->{errors}, $ret->{warnings}) : '';

	return {
		head_part001 => '<!DOCTYPE html>' . $c->open_tag('html', %lang_dir),
		head_part010 =>
			'<head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">',
		head_part300 => join('',
			(map { $c->stylesheet($_) } @{ $common->{third_party_css} }),
			(map { $c->stylesheet($_->{file}) } @{ $common->{extra_css_files} }),
			$option->{displayMode} eq 'MathJax'
			? '<script>window.MathJax ??= { tex: { packages: { "[+]": ["noerrors"] } }, '
				. 'loader: { load: ["[tex]/noerrors"] } };</script>'
			: '',
			(map { $c->javascript($_->[0],    %{ $_->[1] }) } @{ $common->{third_party_js} }),
			(map { $c->javascript($_->{file}, %{ $_->{attributes} }) } @{ $common->{extra_js_files} }),
			$ret->{head_text}),
		head_part400 => $c->tag('title', $maketext->('WeBWorK Problem')),
		head_part999 => '</head>',
		body_part001 => '<body>',
		body_part100 => '<div class="container-fluid p-3">',
		body_part300 => $common->{resultSummary},
		body_part400 => join('',
			$ret->{render_failed}
			? $c->tag('div', class => 'alert alert-danger', $maketext->('This problem could not be displayed.'))
			: '',
			$error_text ? $c->tag('pre', class => 'alert alert-warning', $error_text) : ''),
		body_part500 => $c->open_tag(
			'form',
			id     => 'problemMainForm',
			name   => 'problemMainForm',
			class  => 'problem-main-form',
			method => 'POST',
			action => $args{form_action}
		),
		body_part530 => $c->open_tag('div', id => 'problem_body', class => 'problem-content', %lang_dir),
		body_part550 => $common->{text},
		body_part590 => '</div>',
		body_part700 => $ret->{render_failed} ? '' : $c->tag(
			'div',
			class => 'submit-buttons-container mt-3 d-flex gap-2',
			sub {
				$c->submit_button(
					$maketext->('Preview My Answers'),
					name  => 'previewAnswers',
					class => 'btn btn-primary'
					)
					. $c->submit_button(
						$maketext->('Check Answers'),
						name  => 'submitAnswers',
						class => 'btn btn-primary'
					);
			}
		),
		body_part999 => '</form></div></body></html>',
	};
}

sub output_simple ($c, %args) {
	my $parts = $c->page_parts(%args);
	return $c->render(
		text =>
			join('', map {"$parts->{$_}"} (sort grep {/^head_/} keys %$parts), (sort grep {/^body_/} keys %$parts)),
		format => 'html'
	);
}

# The webwork2 json format: the parts of the HTML page, and the score as a percentage.
sub output_json ($c, %args) {
	my $ret   = $args{ret};
	my $parts = $c->page_parts(%args);
	return $c->render(
		json => {
			(map { $_ => "$parts->{$_}" } keys %$parts),
			score => $args{action} eq 'check' && !$ret->{render_failed}
			? int(100 * ($ret->{result}{score} // 0) + 0.5)
			: 0,
			action => $args{action},
			render_failed => $ret->{render_failed} ? true : false,
			$args{show_errors} ? (errors => $ret->{errors}, warnings => $ret->{warnings}) : (),
		}
	);
}

# The webwork2 raw format: everything that javascript on the page needs to place the problem in a form of its own.
sub output_raw ($c, %args) {
	my ($ret, $option) = @args{qw(ret option)};
	my $common = $c->common(%args);

	return $c->render(
		json => {
			rh_result => {
				text           => $common->{text},
				header_text    => $ret->{head_text},
				flags          => $ret->{flags},
				problem_result => $args{action} eq 'check' ? $ret->{result} : {},
				answers        => $ret->{answers} // {},
				$args{show_errors} ? (errors => $ret->{errors}, warnings => $ret->{warnings}) : (),
			},
			inputs_ref => {
				collection     => $args{id}[0],
				sourceFilePath => $args{id}[1],
				problemSeed    => $args{id}[2],
				displayMode    => $option->{displayMode},
				language       => $option->{language},
			},
			$common->{resultSummary} ? (resultSummary => "$common->{resultSummary}") : (),
			(
				map { $_ => $common->{$_} }
					qw(lang dir extra_css_files extra_js_files third_party_css third_party_js)
			),
			persistent_data => $common->{persistent_data},
			action          => $args{action},
			render_failed   => $ret->{render_failed} ? true : false,
			pg_version      => $c->app->pg_version,
		}
	);
}

# The webwork2 ptx format: the problem in PreTeXt XML, and its answer hashes.
sub output_ptx ($c, %args) {
	my $answers      = $args{ret}{answers} // {};
	my $answerhashes = join(
		'',
		map {
			my $answer = $answers->{$_};
			"<$_ " . join(' ', map { qq{$_="} . xml_escape($answer->{$_} // '') . '"' } sort keys %$answer) . '/>'
		} sort keys %$answers
	);

	$c->res->headers->content_type('text/xml; charset=utf-8');
	return $c->render(
		data => encode_utf8(
			qq{<?xml version="1.0" encoding="UTF-8"?>\n<webwork>\n}
				. "$args{ret}{body_text}\n<answerhashes>$answerhashes</answerhashes>\n</webwork>\n"
		)
	);
}

# The webwork2 tex format: a zip file containing a LaTeX document for the problem.
sub output_tex ($c, %args) {
	return $c->error(500, 'The problem could not be rendered.') unless defined $args{ret}{zip};

	my $name    = $args{id}[1] =~ s{^(?:.*/)?(.*)\.pg$}{$1}r;
	my $headers = $c->res->headers;
	$headers->content_type('application/zip');
	$headers->content_disposition(qq{attachment; filename="$name.zip"});
	return $c->render(data => $args{ret}{zip});
}

1;
