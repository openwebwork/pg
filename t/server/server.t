#!/usr/bin/env perl

BEGIN {
	die "PG_ROOT not found in environment.\n" unless $ENV{PG_ROOT};

   # Use the cached Safe compartment, as bin/pg-server does.  This must be set before WeBWorK::PG::Translator is loaded.
	$ENV{MOJO_MODE} //= 'production';
}

use lib "$ENV{PG_ROOT}/lib";

use Test2::V0;
use Mojo::Base -signatures;
use Test::Mojo;

my $secret   = 'a' x 40;
my $auth     = { Authorization => "Bearer $secret" };
my $problems = "$ENV{PG_ROOT}/t/server/problems";
my $site     = 'https://author.example.org';

# The css and javascript that problems add are built by "npm ci" in the htdocs directory.  A checkout that has not
# been built returns no asset URLs, so the assertions that need them are skipped.
my $assets_built = -e "$ENV{PG_ROOT}/htdocs/static-assets.json";

my %config = (
	secret             => $secret,
	permitted_read_dir => $problems,
	allowed_addresses  => [],
	rate_limit         => { requests => 0, seconds => 60 },
	collections        => {
		private => { directory => $problems },
		public  => {
			directory => $problems,
			public    => 1,
			origins   => [$site],
			allow     => { showSolutions => 1 }
		},
		open => {
			directory   => $problems,
			public      => 1,
			origins     => ['*'],
			allow       => { showCorrectAnswers => 1 },
			show_errors => 1,
			public_url  => 'https://pg.example.org/'
		},
	}
);

sub server (%overrides) {
	my $t = Test::Mojo->new('WeBWorK::PG::Server', { %config, %overrides });
	$t->app->log->level('fatal');
	return $t;
}

my $t = server();

sub request (%request) {
	return { collection => 'private', sourceFilePath => 'pi.pg', problemSeed => 1234, %request };
}

subtest 'Configuration errors are reported' => sub {
	like(
		dies { server(collections => { opl => undef, contrib => undef }) },
		qr/at least one collection/,
		'no collections'
	);
	like(
		dies { server(collections => { x => { directory => '/nonexistent' } }) },
		qr/not a readable directory/,
		'bad directory'
	);
	like(
		dies { server(collections => { x => { directory => $problems, allow => { showSolutions => 2 } } }) },
		qr/Invalid value for the allow setting/,
		'bad allow value'
	);
	like(
		dies { server(collections => { x => { directory => $problems, origins => ['https://a.org/'] } }) },
		qr/Invalid origin/,
		'origin with a path'
	);
	like(dies { server(secret => 'short') }, qr/at least 32 characters/, 'short secret');
	like(
		dies { server(permitted_read_dir => undef) },
		qr/permitted_read_dir must be set to an absolute path/,
		'no permitted_read_dir'
	);
	like(
		dies { server(permitted_read_dir => 'relative') },
		qr/permitted_read_dir must be set to an absolute path/,
		'relative permitted_read_dir'
	);
};

subtest 'Default collections' => sub {
	my %collections = %{ $t->app->collections };
	for (qw(opl contrib)) {
		my $dir = $t->app->pg_envir->{directories}{ $_ eq 'opl' ? 'OPL' : 'Contrib' };
		if (-d $dir) {
			is(
				$collections{$_}{directory},
				Mojo::File::path($dir)->realpath,
				"$_ collection uses the pg_config.yml path"
			);
			is($collections{$_}{public}, 0, "$_ collection is for trusted requests only");
		} else {
			ok(!$collections{$_}, "$_ collection skipped when its directory does not exist");
		}
	}

	my $without = server(collections => { %{ $config{collections} }, contrib => undef });
	ok(!$without->app->collections->{contrib}, 'a default collection can be removed');
	ok($without->app->collections->{private},  'other collections remain');

	my $moved = server(collections => { %{ $config{collections} }, opl => { directory => $problems } });
	is(
		$moved->app->collections->{opl}{directory},
		Mojo::File::path($problems)->realpath,
		'a default collection can be changed'
	);
	my $missing = server(collections => { %{ $config{collections} }, opl => { directory => '/nonexistent' } });
	ok(!$missing->app->collections->{opl}, 'a changed default collection is still optional');
	like(
		dies {
			server(
				collections => { %{ $config{collections} }, opl => { directory => '/nonexistent', optional => 0 } })
		},
		qr/not a readable directory/,
		'a collection that is not optional must exist'
	);
};

subtest 'Trusted and public access' => sub {
	$t->post_ok('/render', json => request())->status_is(401)->json_like('/error' => qr/not public/);
	$t->post_ok('/render', { Authorization => 'Bearer wrong' }, json => request(collection => 'public'))
		->status_is(401)
		->json_like('/error' => qr/Invalid Authorization/);
	$t->post_ok('/render', $auth, json => request())->status_is(200);
	$t->post_ok('/render', json => request(collection => 'public'))->status_is(200);
	$t->post_ok('/render', json => request(collection => 'nope'))
		->status_is(400)
		->json_like('/error' => qr/Unknown collection/);
};

subtest 'Addresses that are not allowed are refused' => sub {
	my $t2 = server(allowed_addresses => ['192.0.2.1']);
	$t2->post_ok('/render', $auth, json => request())->status_is(403);
	$t2->get_ok('/pg_files/js/Problem/generic.js')->status_is(403);
};

subtest 'Problem paths outside of the collection are refused' => sub {
	for my $path ('../pg_problems/blankProblem.pg',
		'/etc/passwd', 'sub/../pi.pg', './pi.pg', 'missing.pg', 'sub', 'sub/', '')
	{
		$t->post_ok('/render', $auth, json => request(sourceFilePath => $path))->status_is(400);
	}
};

subtest 'Invalid requests are refused' => sub {
	$t->post_ok('/render', $auth, json => request(problemSeed => 'x'))->status_is(400);
	$t->post_ok('/render', $auth, json => request(options     => { showSolutions => 1, bogus => 1 }))
		->status_is(400)
		->json_like('/error' => qr/Unknown option bogus/);
	$t->post_ok('/render', $auth, json => request(options => { displayMode => 'tex' }))->status_is(400);
	$t->post_ok('/render', $auth, json => request(inputs  => { AnSwEr0001  => { x => 1 } }))->status_is(400);
	$t->post_ok('/render', $auth, json => request(action  => 'grade'))->status_is(400);
	$t->post_ok('/render', $auth, json => request(format  => 'xml'))->status_is(400);
	$t->post_ok('/render', $auth, json => request(source  => 'DOCUMENT();'))->status_is(200);
};

subtest 'Render a problem as an html page' => sub {
	$t->post_ok('/render', $auth, json => request(formAction => '/practice/1'))
		->status_is(200)
		->content_type_like(qr{text/html})
		->element_exists('form#problemMainForm[action="/practice/1"]')
		->element_exists('input[name="AnSwEr0001"]')
		->element_exists('input[name="submitAnswers"]')
		->element_exists('script[src*="mathjax"]')
		->element_exists('script[src^="/pg_files/js/"]')
		->content_unlike(qr/The solution text/)
		->element_exists_not('.problem-result-summary');
};

subtest 'Trusted requests get the options they ask for' => sub {
	$t->post_ok('/render', $auth, json => request(options => { showSolutions => 1 }))
		->status_is(200)
		->content_like(qr/The solution text/);
};

subtest 'Public requests are limited by the collection' => sub {
	$t->post_ok('/render', json => request(collection => 'public', options => { showSolutions => 1 }))
		->status_is(200)
		->content_like(qr/The solution text/);
	$t->post_ok('/render', json => request(collection => 'open', options => { showSolutions => 1 }))
		->status_is(200)
		->content_unlike(qr/The solution text/);
	$t->post_ok('/render', json => request(collection => 'public', action => 'correctAnswersOnly'))
		->status_is(403)
		->json_like('/error' => qr/not allowed/);
	$t->post_ok('/render', $auth, json => request(collection => 'public', action => 'correctAnswersOnly'))
		->status_is(200);
};

subtest 'Check answers' => sub {
	$t->post_ok('/render', $auth,
		json => request(format => 'json', inputs => { AnSwEr0001 => '3.14159', submitAnswers => 'Check' }))
		->status_is(200)
		->json_is('/action' => 'check')
		->json_is('/score'  => 100)
		->json_like('/body_part550' => qr/name="AnSwEr0001"/)
		->json_like('/body_part500' => qr/problemMainForm/)
		->json_like('/body_part300' => qr/Results for this submission/)
		->json_like('/head_part300' => qr/<script/)
		->json_has('/errors');

	$t->post_ok('/render', $auth,
		json => request(format => 'json', action => 'check', inputs => { AnSwEr0001 => '3' }))
		->status_is(200)
		->json_is('/score' => 0);

	$t->post_ok('/render', $auth,
		json => request(format => 'json', inputs => { AnSwEr0001 => '3.14159', previewAnswers => 'Preview' }))
		->status_is(200)
		->json_is('/action'       => 'preview')
		->json_is('/score'        => 0)
		->json_is('/body_part300' => '');
};

subtest 'The simple format is the json parts joined in order' => sub {
	my $request = request(inputs => { AnSwEr0001 => '3.14159', submitAnswers => 'Check' });
	$t->post_ok('/render', $auth, json => { %$request, format => 'json' })->status_is(200);
	my $parts = $t->tx->res->json;
	my $page  = join('',
		map { $parts->{$_} } (sort grep {/^head_part\d+$/} keys %$parts),
		(sort grep {/^body_part\d+$/} keys %$parts));
	like($page, qr/^<!DOCTYPE html><html [^>]*><head>.*<\/head><body>.*<\/body><\/html>$/s,
		'the parts make a page');

	$t->post_ok('/render', $auth, json => $request)
		->status_is(200)
		->content_type_like(qr{text/html})
		->content_is($page);
};

subtest 'Raw format' => sub {
	$t->post_ok(
		'/render',
		json => request(
			collection => 'public',
			format     => 'raw',
			action     => 'check',
			inputs     => { AnSwEr0001         => '3.14159' },
			options    => { showCorrectAnswers => 2 }
		)
		)
		->status_is(200)
		->json_like('/rh_result/text' => qr/name="AnSwEr0001"/)
		->json_unlike('/rh_result/text' => qr/problemMainForm/)
		->json_is('/rh_result/problem_result/score'     => 1)
		->json_is('/rh_result/answers/AnSwEr0001/score' => 1)
		->json_hasnt('/rh_result/answers/AnSwEr0001/correct_ans')
		->json_is('/rh_result/flags/showPartialCorrectAnswers' => 1)
		->json_like('/resultSummary' => qr/correct/)
		->json_is('/lang'                   => 'en')
		->json_is('/dir'                    => 'ltr')
		->json_is('/inputs_ref/problemSeed' => 1234)
		->json_is('/inputs_ref/collection'  => 'public')
		->json_like('/third_party_css/0'  => qr/bootstrap/)
		->json_like('/third_party_js/2/0' => qr/mathjax/)
		->json_like('/pg_version'         => qr/\S/)
		->json_hasnt('/rh_result/errors');

	$t->json_like('/extra_css_files/0/file' => qr{^/pg_files/})
		->json_is('/extra_css_files/0/external' => 0)
		->json_like('/extra_js_files/0/file' => qr{^/pg_files/})
		->json_has('/extra_js_files/0/attributes/defer')
		if $assets_built;

	$t->post_ok('/render', json => request(collection => 'public', format => 'raw'))
		->status_is(200)
		->json_is('/rh_result/problem_result' => {})
		->json_is('/rh_result/answers'        => {})
		->json_hasnt('/resultSummary');
};

subtest 'correctAnswersOnly shows only the correct answers' => sub {
	$t->post_ok('/render', json => request(collection => 'open', format => 'raw', action => 'correctAnswersOnly'))
		->status_is(200)
		->json_is('/action'                   => 'correctAnswersOnly')
		->json_is('/rh_result/problem_result' => {})
		->json_like('/rh_result/text' => qr/3\.14159/);
};

subtest 'Asset URLs use the public URL of the collection' => sub {
	$t->post_ok('/render', json => request(collection => 'open', format => 'raw', sourceFilePath => 'sub/image.pg'))
		->status_is(200)
		->json_like('/rh_result/text' => qr{src="https://pg\.example\.org/pg_files/tmp/images/[^"]+\.png"});
	$t->json_like('/extra_css_files/0/file' => qr{^https://pg\.example\.org/pg_files/}) if $assets_built;

	my ($image) =
		$t->tx->res->json('/rh_result/text') =~ m{src="https://pg\.example\.org(/pg_files/tmp/images/[^"]+\.png)"};
	$t->get_ok($image)->status_is(200)->content_type_is('image/png');
};

subtest 'PTX format' => sub {
	$t->post_ok('/render', $auth, json => request(format => 'ptx'))
		->status_is(200)
		->content_type_like(qr{text/xml})
		->content_like(qr/^<\?xml version="1\.0" encoding="UTF-8"\?>\n<webwork>/)
		->element_exists('webwork > answerhashes > AnSwEr0001[correct_ans="3.14159"]')
		->content_unlike(qr/<input/);

	$t->post_ok('/render', json => request(collection => 'public', format => 'ptx'))
		->status_is(403)
		->json_like('/error' => qr/correct answers/);
	$t->post_ok('/render', json => request(collection => 'open', format => 'ptx'))->status_is(200);
	$t->post_ok('/render', $auth, json => request(format => 'ptx', action => 'check'))
		->status_is(400)
		->json_like('/error' => qr/only the view and correctAnswersOnly actions/);
};

subtest 'TeX format' => sub {
	skip_all('Archive::Zip is not installed') unless eval { require Archive::Zip; 1 };

	my $unzip = sub ($bytes) {
		open(my $fh, '<', \$bytes) or die $!;
		my $zip = Archive::Zip->new;
		$zip->readFromFileHandle($fh) == Archive::Zip::AZ_OK() or die 'invalid zip file';
		return { map { $_->fileName => $_->isDirectory ? '' : scalar $zip->contents($_) } $zip->members };
	};

	$t->post_ok('/render', $auth, json => request(format => 'tex', options => { showSolutions => 1 }))
		->status_is(200)
		->content_type_is('application/zip')
		->header_like('Content-Disposition' => qr/attachment; filename="pi\.zip"/);
	my $files = $unzip->($t->tx->res->body);
	is([ sort keys %$files ], [ 'pi/', 'pi/PGML.tex', 'pi/hardcopy.tex', 'pi/pg.sty' ], 'zip file contents');
	like(
		$files->{'pi/hardcopy.tex'},
		qr/\\documentclass\{article\}.*\\usepackage\{pg\}.*\\begin\{document\}/s,
		'document preamble'
	);
	like($files->{'pi/hardcopy.tex'}, qr/The solution text/, 'solution included');
	unlike($files->{'pi/hardcopy.tex'}, qr/Correct Answers/, 'no correct answers for view');

	$t->post_ok('/render', $auth, json => request(format => 'tex', action => 'correctAnswersOnly'))->status_is(200);
	like(
		$unzip->($t->tx->res->body)->{'pi/hardcopy.tex'},
		qr/Correct Answers:.*3\.14159/s,
		'correct answers for correctAnswersOnly'
	);

	$t->post_ok('/render', $auth, json => request(format => 'tex', sourceFilePath => 'sub/image.pg'))
		->status_is(200)
		->header_like('Content-Disposition' => qr/filename="image\.zip"/);
	$files = $unzip->($t->tx->res->body);
	ok($files->{'image/dot.png'}, 'image included');
	like($files->{'image/hardcopy.tex'}, qr/\{dot\.png\}/, 'image referenced by its name in the zip file');
	unlike($files->{'image/hardcopy.tex'}, qr{\Q$problems\E}, 'no server paths in the document');

	$t->post_ok('/render',
		json => request(collection => 'public', format => 'tex', options => { showSolutions => 1 }))
		->status_is(200);
	like($unzip->($t->tx->res->body)->{'pi/hardcopy.tex'}, qr/The solution text/, 'public tex allowed solutions');
	$t->post_ok('/render',
		json => request(collection => 'open', format => 'tex', options => { showSolutions => 1 }))->status_is(200);
	unlike($unzip->($t->tx->res->body)->{'pi/hardcopy.tex'}, qr/The solution text/, 'public tex limited solutions');
};

subtest 'permitted_read_dir bounds problem file reads' => sub {
	# The image file is inside the configured permitted_read_dir, so the problem may link to it.
	$t->post_ok('/render', $auth,
		json => request(collection => 'open', format => 'raw', sourceFilePath => 'sub/image.pg'))
		->status_is(200)
		->json_unlike('/rh_result/warnings' => qr/unsafe path/);

	# With a permitted_read_dir that does not contain the image, reading it is refused.
	server(permitted_read_dir => "$ENV{PG_ROOT}/conf")
		->post_ok('/render', $auth,
			json => request(collection => 'open', format => 'raw', sourceFilePath => 'sub/image.pg'))
		->status_is(200)
		->json_like('/rh_result/warnings' => qr/unsafe path/);
};

subtest 'Problem errors and warnings' => sub {
	my %warning = (sourceFilePath => 'sub/warning.pg');

	$t->post_ok('/render', $auth, json => request(%warning))->status_is(200)->content_unlike(qr/Test warning/);
	$t->post_ok('/render', $auth, json => request(%warning, format => 'json'))
		->status_is(200)
		->json_like('/warnings' => qr/Test warning/)
		->json_unlike('/body_part400' => qr/Test warning/);
	$t->post_ok('/render', $auth, json => request(%warning, format => 'raw'))
		->status_is(200)
		->json_like('/rh_result/warnings' => qr/Test warning/);

	$t->post_ok('/render', json => request(%warning, collection => 'public', format => 'raw'))
		->status_is(200)
		->json_hasnt('/rh_result/warnings');
	$t->post_ok('/render', json => request(%warning, collection => 'public'))
		->status_is(200)
		->content_unlike(qr/Test warning/);

	$t->post_ok('/render', json => request(%warning, collection => 'open'))
		->status_is(200)
		->content_like(qr/<pre class="alert alert-warning">[^<]*Test warning/);
};

subtest 'Cross origin requests' => sub {
	$t->options_ok('/render', { Origin => $site })
		->status_is(204)
		->header_is('Access-Control-Allow-Origin'  => $site)
		->header_is('Access-Control-Allow-Methods' => 'POST');

	$t->post_ok('/render', { Origin => $site }, json => request(collection => 'public'))
		->status_is(200)
		->header_is('Access-Control-Allow-Origin'   => $site)
		->header_is('Access-Control-Expose-Headers' => 'Content-Disposition');

	# The collection "open" allows any origin, so any origin gets the CORS header, but other sites may not use "public".
	$t->post_ok('/render', { Origin => 'https://other.example.org' }, json => request(collection => 'public'))
		->status_is(403)
		->json_like('/error' => qr/may not use this collection/);
	$t->post_ok('/render', { Origin => 'https://other.example.org' }, json => request(collection => 'open'))
		->status_is(200);

	my $t2 = server(collections => { public => $config{collections}{public} });
	$t2->options_ok('/render', { Origin => 'https://other.example.org' })
		->status_is(204)
		->header_exists_not('Access-Control-Allow-Origin');

	$t->get_ok('/pg_files/js/Problem/generic.js')->header_is('Access-Control-Allow-Origin' => '*');
	server(collections => { private => $config{collections}{private} })
		->get_ok('/pg_files/js/Problem/generic.js')
		->header_exists_not('Access-Control-Allow-Origin');
};

subtest 'Public requests are rate limited' => sub {
	my $t2 = server(rate_limit => { requests => 2, seconds => 60 });
	$t2->post_ok('/render', json => request(collection => 'public'))->status_is(200) for 1 .. 2;
	$t2->post_ok('/render', json => request(collection => 'public'))->status_is(429);
	$t2->post_ok('/render', $auth, json => request(collection => 'public'))->status_is(200);
};

subtest 'Form fields cannot change the seed' => sub {
	my $request = request(format => 'json', inputs => { AnSwEr0001 => '3.14159', submitAnswers => 'Check' });
	$request->{inputs}{problemSeed} = 1;
	$t->post_ok('/render', $auth, json => $request)->status_is(200)->json_is('/score' => 100);
};

subtest 'Persistent problem data round trips through a signed form field' => sub {
	my $request = request(sourceFilePath => 'sub/counter.pg');

	$t->post_ok('/render', $auth, json => $request)->status_is(200)->content_like(qr/Render count: 1/);
	my $signed = $t->tx->res->dom->at('input[name="pg_persistent_data"]')->attr('value');
	ok $signed, 'the page has signed persistent data';

	$t->post_ok('/render', $auth, json => { %$request, inputs => { pg_persistent_data => $signed } })
		->status_is(200)
		->content_like(qr/Render count: 2/);

	my $tampered = $signed =~ s/^([^.]*)/Mojo::Util::b64_encode('{"count":41}', '')/er;
	$t->post_ok('/render', $auth, json => { %$request, inputs => { pg_persistent_data => $tampered } })
		->status_is(200)
		->content_like(qr/Render count: 1/);

	$t->post_ok('/render', $auth,
		json => { %$request, problemSeed => 99, inputs => { pg_persistent_data => $signed } })
		->status_is(200)
		->content_like(qr/Render count: 1/);

	$t->post_ok('/render', $auth,
		json => { %$request, collection => 'public', inputs => { pg_persistent_data => $signed } })
		->status_is(200)
		->content_like(qr/Render count: 1/);

	$t->post_ok('/render', json => { %$request, collection => 'public', format => 'raw' })
		->status_is(200)
		->json_like('/rh_result/text'  => qr/name="pg_persistent_data"/)
		->json_like('/persistent_data' => qr/\./);
};

subtest 'Static files' => sub {
	$t->get_ok('/pg_files/js/Problem/generic.js')->status_is(200)->header_is('X-Content-Type-Options' => 'nosniff');
	$t->get_ok('/pg_files/../lib/WeBWorK/PG.pm')->status_is(404);
	$t->get_ok('/pg_files/js/%2e%2e/%2e%2e/package.json')->status_is(404);
	$t->get_ok('/pg_files/.gitignore')->status_is(404);
};

done_testing;
