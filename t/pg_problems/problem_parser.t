#!/usr/bin/env perl

die "PG_ROOT not found in environment.\n" unless $ENV{PG_ROOT};
use lib "$ENV{PG_ROOT}/lib";
use lib "$ENV{PG_ROOT}/../webwork2/lib";    # needed for WeBWorK::Utils::Tags

use File::Basename qw(dirname);
use File::Temp     qw(tempfile);
use Test2::V0;

use WeBWorK::PG;
use WeBWorK::PG::ProblemParser;

my @problem_cases = (
	[
		'FormulaWithFraction.pg',
		<<'END_SOURCE',
DOCUMENT();

loadMacros('PGstandard.pl', 'MathObjects.pl', 'PGML.pl', 'contextFraction.pl');

Context('Fraction');
$formula = Compute('(1/2) x^3')->reduce;

BEGIN_PGML

[`` [$formula] = ``] [_]{$formula}

END_PGML

ENDDOCUMENT();
END_SOURCE
		[1234]
	],
	[
		'Matrix.pg',
		<<'END_SOURCE',
DOCUMENT();

loadMacros('PGstandard.pl', 'PGML.pl', 'PGcourse.pl');

Context('Matrix');

$A = Matrix([
	[ random(-5, 5), random(-5, 5), random(-5, 5) ],
	[ random(-5, 5), random(-5, 5), random(-5, 5) ],
]);

$B = Matrix([
	[ random(-5, 5), random(-5, 5), random(-5, 5) ],
	[ random(-5, 5), random(-5, 5), random(-5, 5) ],
]);

$answer = $A * ($B->transpose);

BEGIN_PGML
Suppose

>> [``A = [$A]``] and [``B = [$B].``] <<

Evaluate the following matrix product.

[`A B^T =`] [_____]*{$answer}
END_PGML
ENDDOCUMENT();

__DATA__
---
testing:
- seed: 123456
  answers: [0, -22, 0, -4]
END_SOURCE
		[123456]
	],
	[
		'Formula.pg',
		<<'END_SOURCE',
DOCUMENT();

loadMacros('PGstandard.pl', 'PGML.pl', 'PGcourse.pl');

$a = non_zero_random(-5, 5);
$n = random(2, 8);

$f = Compute("$a x^$n")->reduce;
$df = $f->D('x')->reduce;

BEGIN_PGML
Find the derivative of [`` f(x) = [$f] ``]

[`` f'(x) = ``] [_]{$df}
END_PGML

ENDDOCUMENT();

__DATA__
---
testing:
- seed: 123456
  answers:
  - '8x^3'
- seed: 3114
  answers:
  - '15x^4'
- seed: 3733
  answers:
  - '-8x^3'
END_SOURCE
		[ 123456, 3114, 3733 ]
	],
	[
		'RMA.pg',
		<<'END_SOURCE',
DOCUMENT();

loadMacros('PGstandard.pl', 'PGML.pl', 'parserRadioMultiAnswer.pl', 'PGcourse.pl');

$y = random(0, 4);

$rma = RadioMultiAnswer(
	[
		[ 'The equation of the line is \(y = \) %s.', '2x' ],
		['No such line exists.']
	],
	$y < 4 ? 1 : 0
);

BEGIN_PGML
Is there a line through the points [`(0, 0)`], [`(1, 2)`], and [`(2, [$y])`]?
If there is, then give the equation for this line.

[_]{$rma}
END_PGML

BEGIN_PGML_SOLUTION
Solution explanation goes here.
END_PGML_SOLUTION

ENDDOCUMENT();
END_SOURCE
		[ 1234, 123456 ]
	]
);

for my $problem_case (@problem_cases) {
	my ($problem_name, $source, $seeds) = @$problem_case;
	subtest $problem_name => sub {
		my ($source_file, $source_path) = tempfile(SUFFIX => '.pg');
		print {$source_file} $source or die "Unable to write test problem: $!";
		close $source_file           or die "Unable to close test problem: $!";

		my $problem = WeBWorK::PG::ProblemParser->new(path => $source_path, library_root => dirname($source_path));
		for my $seed (@$seeds) {
			my $correct_answers = $problem->extractAllCorrectAnswers($seed);
			ok(scalar keys %$correct_answers, "correct answers are extracted for seed $seed");

			my $problem_source = $problem->{problem_source};
			my $pg             = WeBWorK::PG->new(
				r_source    => \$problem_source,
				problemSeed => $seed,
				inputs_ref  => $correct_answers,
				$problem->pg_options
			);
			is($pg->{result}{score}, 1, "extracted answers pass for seed $seed");
		}
	};
}

done_testing;
