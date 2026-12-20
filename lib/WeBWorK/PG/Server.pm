package WeBWorK::PG::Server;
use Mojo::Base 'Mojolicious', -signatures;

use Digest::SHA qw(hmac_sha256_hex);
use Mojo::File  qw(path);
use Mojo::JSON  qw(decode_json);
use Mojo::URL;
use YAML::XS qw(LoadFile);

use WeBWorK::PG;
use WeBWorK::PG::Environment;
use WeBWorK::PG::Localize;
use WeBWorK::PG::Server::Controller;

=head1 NAME

WeBWorK::PG::Server - Render PG problems for web pages without webwork2

=head1 SYNOPSIS

Start the server (see L</CONFIGURATION> first):

    PG_ROOT=/opt/webwork/pg /opt/webwork/pg/bin/pg-server daemon -l http://127.0.0.1:3010

Render a problem:

    POST /render HTTP/1.1
    Content-Type: application/json

    {
        "collection":     "calculus",
        "sourceFilePath": "derivatives/power-rule.pg",
        "problemSeed":    1234,
        "action":         "check",
        "inputs":         { "AnSwEr0001": "3x^2" },
        "options":        { "showSolutions": 1 },
        "format":         "raw"
    }

=head1 DESCRIPTION

This is a small Mojolicious application that renders PG problems and checks
answers for web pages, without a webwork2 server.  Any page can use it: a web
application that builds requests on its server, or a static page whose
javascript builds requests in the browser (an online textbook, for example).
Nothing is recorded: answers are checked by rendering the problem again with
the same seed and the submitted answers.

=head2 Collections

The problems that can be rendered are organized into collections.  A
collection is a directory of problems on this server, with settings that say
who may use it and what they may ask for.  A render request names a collection
and the path of a problem file inside its directory.  There is no way to send
PG source in a request, so the server only ever runs problem code that is on
this server.  Problem paths must end in C<.pg>, may not contain C<..> or hidden
path components, and must resolve (after symbolic links) to a file inside the
collection directory.

By default there are two collections for trusted requests: C<opl> and
C<contrib>, the OpenProblemLibrary and Contrib directories of the Open Problem
Library at the locations set in F<conf/pg_config.yml>.  They have the setting
C<optional: 1>, so they are skipped if their directories do not exist.  So with the Open Problem Library
installed, a request such as

    { "collection": "opl", "sourceFilePath": "Rochester/setDerivatives20Antideriv/S04.10.Antiderivatives.PTP03.pg",
      "problemSeed": 1234 }

works without configuring any collections.

=head2 Trusted and public requests

A request is trusted if it carries the shared secret in the header

    Authorization: Bearer <secret>

This is for a web application that builds render requests itself, and decides
the seed and options.  Trusted requests may use any collection, and their
options are used as given.

A request without the secret is public.  This is for pages where the request is
built by javascript in the visitor's browser.  Public requests:

=over

=item *

may only use collections with C<public: 1>,

=item *

have their options limited by the C<allow> settings of the collection (an
option asking for more than the collection allows is reduced to what the
collection allows, and the C<correctAnswersOnly> action and the C<ptx> format
are refused unless the collection allows C<showCorrectAnswers>),

=item *

are refused if they come from a browser on a site that is not in the
C<origins> of the collection (see L</Cross origin requests>), and

=item *

are limited by C<rate_limit> per client address.

=back

Never add the secret to requests that a browser builds.  For example, a reverse
proxy that forwards a page's javascript requests to this server must not add
the secret, as the browser would then be able to set any option.

=head2 Deployments

=over

=item Behind a reverse proxy on the site's own server

Run this server on a local address, and have the site's web server forward a
path on the site, such as C</pg/>, to it (removing the C</pg> prefix).  Set
C<public_url> to C</pg>.  Then browsers send requests to the site itself, and
no cross origin requests are needed.  Start the server with the C<--proxy>
option (or use the C<proxy> setting of hypnotoad) so that the rate limit uses
the address of the browser, and not the address of the proxy.  For nginx:

    location /pg/ {
        proxy_pass http://127.0.0.1:3010/;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    }

=item Hosted for sites elsewhere

For a site on static hosting (such as GitHub Pages), run this server on a host
that browsers can reach, set C<public_url> to its public URL (for example
C<https://pg.example.org>), set C<allowed_addresses> to an empty list, and list
the site's origin (for example C<https://author.github.io>) in the C<origins>
of its collection.  The problem files must be on this host, so they have to be
copied from wherever the site keeps them, for example by a scheduled
C<git pull> or by a deployment job.

=back

=head2 Cross origin requests

For public collections with C<origins>, this server answers CORS preflight
requests for C</render>, and adds C<Access-Control-Allow-Origin> to responses
for browsers on those origins, with C<Access-Control-Expose-Headers> so that
the page can read the C<Content-Disposition> header (the name of the C<tex>
format's zip file).  It also adds C<Access-Control-Allow-Origin: *>
to static files, which browsers require for fonts loaded from another origin.
C<origins> may contain C<*> to allow any site.  Note that the C<Origin> header
is only a restriction on what browsers will do.  It is not authentication.

=head1 THE RENDER REQUEST

C<POST /render> takes a JSON object with the following keys.

=over

=item collection (required)

The name of a collection in the configuration.

=item sourceFilePath (required)

The path of the problem file relative to the collection directory.

=item problemSeed (required)

A positive integer.

=item action (default: see below)

One of

=over

=item view

Show the problem.  Answers in C<inputs> are filled in, but not checked.

=item preview

Show previews of the answers in C<inputs> without saying whether they are
correct.

=item check

Check the answers in C<inputs>, and show which are correct.  Correct answers
are shown too if the C<showCorrectAnswers> option allows it.

=item correctAnswersOnly

Show only the correct answers, in place of the feedback for each answer.  This
is PG's correct answers only mode, which webwork2 uses for the
C<WWcorrectAnsOnly> parameter of C<render_rpc>.  For the C<tex> format, add a
list of the correct answers after the problem, as webwork2 does for
C<WWcorrectAns>.

=back

The C<tex> and C<ptx> formats support only C<view> and C<correctAnswersOnly>.

If C<action> is not given, then it is C<check> if C<inputs> contains
C<submitAnswers>, C<preview> if C<inputs> contains C<previewAnswers>, and
C<view> otherwise.  Those are the names of the buttons in the form that the
C<simple> and C<json> formats produce.

=item inputs (default: {})

The form fields of the problem.  Each value is a string, or an array of
strings for a field with multiple values.  Form fields that would change the
seed, the display mode, or debugging output are discarded.

=item options (default: {})

=over

=item displayMode

C<MathJax> (default) or C<plainText>.  The C<tex> and C<ptx> formats use
the C<tex> and C<PTX> display modes instead.

=item language

A language code such as C<en> or C<es>.  Default C<en>.

=item showHints, showSolutions, forceScaffoldsOpen

0 (default) or 1.

=item showCorrectAnswers

0 (default), 1 (correct answers can be revealed after checking answers), or 2
(correct answers are shown after checking answers).

=back

Any other key is an error.

=item format (default: simple)

C<simple>, C<json>, C<raw>, C<ptx>, or C<tex>, described below.  These are
named after the C<outputformat> values of webwork2's C<render_rpc>.

=item formAction (default: '')

For the C<simple> and C<json> formats, the URL the generated form submits to.
The default empty value submits to the URL of the current page.

=back

=head1 RESPONSE FORMATS

The formats are named after the C<outputformat> values of webwork2's
C<render_rpc>, and their output follows webwork2's where that is possible.
The differences are noted below.  The C<json> and C<raw> formats include
errors and warnings from the problem for trusted requests, and for public
requests for a collection with C<show_errors: 1>, and so does the log file in
the C<tex> format.  The pages of the C<simple> and C<json> formats only show them
for a collection with C<show_errors: 1>, since a web application usually shows
these pages to visitors as they are.

=head2 simple

A complete HTML page with the problem in a form, and buttons to preview and
check answers.  This is useful for testing, and for a web application that
shows each problem on a page of its own.

=head2 json

The C<simple> page in parts, for a web application that builds its page from
them, as in webwork2.  The page is the C<head_part> values in the order of
their keys, followed by the C<body_part> values in the order of their keys:

    {
        "head_part001":  "<!DOCTYPE html><html lang=\"en\" dir=\"ltr\">",
        "head_part010":  "<head><meta charset=\"utf-8\">...",
        "head_part300":  "<link ...><script ...>...",
        ...
        "body_part550":  "...the problem...",
        ...
        "body_part999":  "</form></div></body></html>",
        "score":         50,
        "action":        "check",
        "render_failed": false
    }

C<score> is the percentage score for the C<check> action, and 0 otherwise.
Unlike webwork2, there is no C<hidden_input_field> (the problem needs no hidden
fields beyond those in it), and no C<real_webwork_*> URLs.

=head2 raw

Everything that javascript on a page needs to place the problem in a form of its
own:

    {
        "rh_result": {
            "text":           "<div class=\"PGML\">...</div>",
            "header_text":    "",
            "flags":          { "showPartialCorrectAnswers": 1, "hintExists": 0,
                                "solutionExists": 1, "error_flag": 0 },
            "problem_result": { "score": 0.5, "summary": "...", "msg": "" },
            "answers":        { "AnSwEr0001": { "score": 1, "ans_message": "" } }
        },
        "inputs_ref":      { "collection": "calculus", "sourceFilePath": "...",
                             "problemSeed": 1234, "displayMode": "MathJax", "language": "en" },
        "resultSummary":   "<h2 ...>Results for this submission</h2><div role=\"alert\">...</div>",
        "lang":            "en",
        "dir":             "ltr",
        "extra_css_files": [ { "file": "https://pg.example.org/pg_files/js/Problem/problem.min.css",
                               "external": 0 }, ... ],
        "extra_js_files":  [ { "file": "https://pg.example.org/pg_files/js/Feedback/feedback.min.js",
                               "external": 0, "attributes": { "defer": null } }, ... ],
        "third_party_css": [ ...Bootstrap... ],
        "third_party_js":  [ [ ...jQuery..., {} ], [ ...Bootstrap..., {} ], [ ...MathJax..., { "defer": null } ] ],
        "persistent_data": "",
        "action":          "check",
        "render_failed":   false,
        "pg_version":      "2.21"
    }

Place C<text> in a form, inside an element with the C<problem-content> class,
and load the files in C<extra_css_files> and C<extra_js_files>, the libraries
in C<third_party_css> and C<third_party_js> (unless the page already has them),
and C<header_text> (usually empty).  When the visitor submits the form, send
all of its fields as C<inputs>.  C<text> includes a hidden field with the
signed C<persistent_data> if the problem has any, so that it is returned with
the form fields.

The differences from webwork2 are:

=over

=item *

The C<file> of each entry in C<extra_css_files> and C<extra_js_files> is the
URL to load, including C<public_url>, so it does not need to be combined with
the address of this server.

=item *

C<problem_result>, C<answers>, and C<resultSummary> are only filled in for the
C<check> action, and each answer has only C<score> and C<ans_message>.  The
full answer hashes contain the correct answers.

=item *

C<inputs_ref> only has the values that identify the problem, and not every
input of the request.

=item *

There is no C<webwork_js_config>, C<input>, or C<ww_version>, and
C<persistent_data>, C<action>, and C<render_failed> are added.

=back

=head2 ptx

The problem in PreTeXt XML, for building a PreTeXt document, followed by its
answer hashes:

    <?xml version="1.0" encoding="UTF-8"?>
    <webwork>
    ...the problem...
    <answerhashes><AnSwEr0001 correct_ans="3.14159" ... /></answerhashes>
    </webwork>

The answer hashes contain the correct answers, so public requests may only use
this format for collections that allow C<showCorrectAnswers>.

=head2 tex

A zip file with a directory named after the problem file, containing
C<hardcopy.tex> (a LaTeX document with the problem), the C<pg.sty> and
C<PGML.tex> files it uses, the images in the problem, and
C<hardcopy-generation-errors.log> if there are errors that may be shown.  The
document uses the article class with no header, like the empty hardcopy theme
of webwork2.  Unlike webwork2, there is no C<pdf> format, as this server does
not run LaTeX.

=head1 CONFIGURATION

Copy C<conf/pg_server.dist.yml> to C<conf/pg_server.yml>, set C<secret>, and
add collections.  The file documents each setting.

C<permitted_read_dir> is the only directory that problem code may read files
from, and every collection directory must be inside it.  Keep it as narrow as
possible: a problem is code that runs as the server's user, so anything
readable there, readable by that user, can be shown to a visitor.  The default
is C</opt/webwork/libraries>, which holds the problem libraries.  A broader
directory is dangerous: C</opt/webwork>, for example, would let problems read a
co-hosted webwork2's configuration files.  This setting replaces the
C<permitted_read_dir> in C<conf/pg_config.yml> for the server's renders, so
webwork2 on the same host is unaffected.  The directories for static files are
still taken from C<conf/pg_config.yml>.

The secret may stay in C<conf/pg_server.yml>, since the default
C<permitted_read_dir> does not include C<conf>.  If you widen
C<permitted_read_dir> to include the configuration file, problem code could
read it, so set the secret with the C<PG_SERVER_SECRET> environment variable
instead (for example with a systemd C<EnvironmentFile> that only root can
read); it takes precedence over the file.  The server logs a warning at startup
if the secret is in a file inside C<permitted_read_dir>.

=cut

# The settings of a collection's allow hash, and the largest value of each.
my %ALLOW = (showHints => 1, showSolutions => 1, forceScaffoldsOpen => 1, showCorrectAnswers => 2);

# Settings derived from the configuration at startup.
has pg_envir   => sub { WeBWorK::PG::Environment->new };
has pg_version => sub { require PGcore; $PGcore::PG_VERSION || 'unknown' };
has have_zip   => sub {
	eval { require Archive::Zip; 1 } ? 1 : 0;
};
has collections        => sub { {} };
has cors_origins       => sub { {} };
has allowed_addresses  => undef;
has macros_path        => sub { [] };
has third_party_css    => sub { [] };
has third_party_js     => sub { [] };
has mathjax_js         => undef;
has html_dir           => undef;
has html_url           => '';
has permitted_read_dir => undef;
has temp_url           => '';
has help_url           => '';
has static_assets      => sub { {} };

# State kept by each worker process.
has active_renders => 0;
has rate_limits    => sub { {} };

sub startup ($app) {
	my $config = $app->load_server_config;
	my $envir  = $app->pg_envir;

	$app->secrets([ hmac_sha256_hex('mojolicious secrets', $config->{secret}) ]);
	$app->max_request_size($config->{max_request_size});
	$WeBWorK::PG::TIMEOUT = $config->{timeout} if $config->{timeout};

	$app->collections($app->load_collections($config));
	$app->permitted_read_dir($config->{permitted_read_dir});

	# The origins that may make cross origin requests for some public collection.
	$app->cors_origins(
		{ map { $_ => 1 } map { @{ $_->{origins} } } grep { $_->{public} } values %{ $app->collections } });

	$app->allowed_addresses({ map { $_ => 1 } @{ $config->{allowed_addresses} } })
		if @{ $config->{allowed_addresses} // [] };
	$app->macros_path([ @{ $envir->{directories}{macrosPath} }, @{ $config->{extra_macros_path} // [] } ]);
	$app->third_party_css([ @{ $config->{page}{css} } ]);
	$app->third_party_js([ map { [ $_, {} ] } @{ $config->{page}{js} } ]);
	$app->mathjax_js([ $config->{page}{mathjax}, { defer => undef } ]);

	$app->log->warn('The Archive::Zip perl module is not installed, so the tex format is not available.')
		unless $app->have_zip;

	$app->controller_class('WeBWorK::PG::Server::Controller');

	$app->routes->namespaces(['WeBWorK::PG::Server']);
	my $r = $app->routes->under('/' => sub ($c) { return $c->address_allowed });

	$r->options('/render')->to('controller#preflight');
	$r->post('/render')->to('controller#render_problem');

	# Generated and aliased files.  This route is added before the html route, because the default temporary directory
	# is inside the html directory, and the default temporary URL is inside the html URL.
	$app->temp_url(url_path($envir->{URLs}{tempURL}));
	$r->get($app->temp_url . '/*file')
		->to('controller#static_file', directory => path($envir->{directories}{html_temp}));

	# The PG javascript, css, and help files.
	$app->html_url(url_path($envir->{URLs}{html}));
	$app->help_url(url_path($envir->{URLs}{localHelpURL}));
	$app->html_dir(path($envir->{directories}{html}));
	$r->get($app->html_url . '/*file')->to('controller#static_file', directory => $app->html_dir);

	# The minified file names generated by "npm install" in htdocs.
	my $assets_file = $app->html_dir->child('static-assets.json');
	if (-r $assets_file) {
		$app->static_assets(decode_json($assets_file->slurp));
	} else {
		$app->log->warn("$assets_file was not found. Run \"npm ci\" in the htdocs directory.");
	}

	return;
}

# Load the dist configuration file, override it with the local configuration file (or the configuration given to the
# constructor, as in tests), and check the values that the server cannot run without.
sub load_server_config ($app) {
	my $dist_file = path($ENV{PG_ROOT}, 'conf', 'pg_server.dist.yml');
	die "Cannot read the server defaults file $dist_file\n" unless -r $dist_file;
	my $config = LoadFile($dist_file);

	my ($overrides, $local_file);
	if ($app->config->{config_override}) {
		$overrides = { %{ $app->config } };
	} else {
		$local_file = path($ENV{PG_SERVER_CONFIG} // ($ENV{PG_ROOT}, 'conf', 'pg_server.yml'))->to_abs;
		$overrides  = LoadFile($local_file) if -r $local_file;
	}

	# The collections are merged separately, so that a collection set to null in the local file removes the default.
	my $collections = $config->{collections} // {};
	if (ref $overrides eq 'HASH' && exists $overrides->{collections}) {
		$overrides = {%$overrides};
		my $local = delete $overrides->{collections};
		die "The collections setting must be a hash.\n" unless ref $local eq 'HASH';
		for (keys %$local) {
			if (defined $local->{$_}) {
				$collections->{$_} = WeBWorK::PG::Environment::deepCopy($collections->{$_}, $local->{$_});
			} else {
				delete $collections->{$_};
			}
		}
	}

	$config = WeBWorK::PG::Environment::deepCopy($config, $overrides) if $overrides;
	$config->{collections} = $collections;

	die "permitted_read_dir must be set to an absolute path.\n"
		unless defined $config->{permitted_read_dir} && $config->{permitted_read_dir} =~ m{^/};

	$config = WeBWorK::PG::Environment::replacePlaceholders(
		$config,
		{
			pg_root     => $ENV{PG_ROOT},
			OPL_dir     => $app->pg_envir->{directories}{OPL},
			Contrib_dir => $app->pg_envir->{directories}{Contrib}
		}
	);

	if ($ENV{PG_SERVER_SECRET}) {
		$config->{secret} = $ENV{PG_SERVER_SECRET};
	} elsif ($local_file
		&& ref $overrides eq 'HASH'
		&& defined $overrides->{secret}
		&& WeBWorK::PG::IO::path_is_subdir("$local_file", $config->{permitted_read_dir}))
	{
		# Problem code can read any file inside permitted_read_dir that the server can read, and could show it.
		$app->log->warn("The server secret is in $local_file, which problems can read because it is inside "
				. "permitted_read_dir ($config->{permitted_read_dir}).  Set the secret with the PG_SERVER_SECRET "
				. 'environment variable instead (for example with a systemd EnvironmentFile), or move the file '
				. 'outside permitted_read_dir.');
	}
	die "The server secret must be at least 32 characters long.  Set it in the local configuration file or with "
		. "PG_SERVER_SECRET.\n"
		unless defined $config->{secret} && length($config->{secret}) >= 32;

	die "public_url must be empty, a path such as /pg, or a URL such as https://pg.example.org.\n"
		unless valid_public_url($config->{public_url});

	$app->config($config);
	return $config;
}

# Check the collections in the configuration, and return them with defaults filled in.
sub load_collections ($app, $config) {
	my $collections = $config->{collections};
	die "The collections setting must be a hash.\n" unless ref $collections eq 'HASH';

	my %checked;
	for my $name (sort keys %$collections) {
		my $collection = $collections->{$name};
		die "Invalid collection name \"$name\".  Use letters, digits, '_', '-', and '.'.\n"
			unless $name =~ /^[\w.\-]{1,64}$/;
		die "The settings for the collection $name must be a hash.\n" unless ref $collection eq 'HASH';

		my $directory = path($collection->{directory} // '');
		unless ($collection->{directory} && -d $directory && -r $directory) {
			die "The directory \"$directory\" of the collection $name is not a readable directory.\n"
				unless $collection->{optional};
			$app->log->warn("Skipping the collection $name, because its directory \"$directory\" does not exist.");
			next;
		}

		my $origins = $collection->{origins} // [];
		die "The origins of the collection $name must be a list.\n" unless ref $origins eq 'ARRAY';
		for (@$origins) {
			die
				"Invalid origin \"$_\" for the collection $name.  Use '*' or a value such as https://author.github.io.\n"
				unless defined $_ && ($_ eq '*' || m{^https?://[^/\s]+$});
		}

		my $allow = $collection->{allow} // {};
		die "The allow setting of the collection $name must be a hash.\n" unless ref $allow eq 'HASH';
		for (keys %$allow) {
			die "Unknown allow setting $_ for the collection $name.\n" unless exists $ALLOW{$_};
			die "Invalid value for the allow setting $_ of the collection $name.\n"
				unless defined $allow->{$_} && $allow->{$_} =~ /^\d$/ && $allow->{$_} <= $ALLOW{$_};
		}

		die "Invalid public_url for the collection $name.\n" unless valid_public_url($collection->{public_url});

		$checked{$name} = {
			name        => $name,
			directory   => $directory->realpath,
			public      => $collection->{public} ? 1 : 0,
			origins     => [@$origins],
			allow       => { (map { $_ => 0 } keys %ALLOW), %$allow },
			show_errors => $collection->{show_errors} ? 1 : 0,
			public_url  => ($collection->{public_url} // $config->{public_url} // '') =~ s{/+$}{}r,
		};
	}

	die "Add at least one collection with a directory that exists to the configuration.  "
		. "See conf/pg_server.dist.yml.\n"
		unless %checked;

	return \%checked;
}

sub valid_public_url ($url) {
	return !defined $url || $url eq '' || $url =~ m{^/[^\s]*$} || $url =~ m{^https?://[^/\s]+(/[^\s]*)?$};
}

# The path of a URL from the PG configuration, which may be a full URL, without the trailing slash.
sub url_path ($url) {
	return Mojo::URL->new($url)->path->to_string =~ s{/+$}{}r;
}

# Return the maketext function for a language.  These are cached, up to a limit, since requests can name any language.
sub maketext ($app, $language) {
	my $cache = $app->{maketext_cache} //= {};
	return $cache->{$language} // do {
		my $maketext = WeBWorK::PG::Localize::getLoc($language);
		$cache->{$language} = $maketext if keys %$cache < 100;
		$maketext;
	};
}

# Return the URL for a PG static file requested by a problem with ADD_JS_FILE or ADD_CSS_FILE, for a collection with the
# given public URL.  Use the minified file if there is one, and the right to left version of a css file if the problem
# is right to left.  The paths are cached, since they only change when the server is updated.
sub asset_url ($app, $file, $public_url, $rtl = 0) {
	my $cache = $app->{asset_paths} //= {};
	my $key   = ($rtl ? 'rtl:' : '') . $file;

	unless (exists $cache->{$key}) {
		my $assets   = $app->static_assets;
		my $rtl_file = $rtl && $file =~ /\.css$/ ? $file =~ s/\.css$/.rtl.css/r : undef;
		$cache->{$key} =
			$rtl_file && $assets->{$rtl_file} ? $assets->{$rtl_file}
			: $assets->{$file}                ? $assets->{$file}
			: -f $app->html_dir->child($file) ? $file
			:                                   undef;
		$app->log->warn("The asset $file requested by a problem was not found.") unless defined $cache->{$key};
	}

	return defined $cache->{$key} ? "$public_url" . $app->html_url . "/$cache->{$key}" : undef;
}

1;
