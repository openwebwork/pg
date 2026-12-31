#!/usr/bin/env perl

=head1 MathObjects - List

Test the answer checking of List math objects.

=cut

use Test2::V0 '!E', { E => 'EXISTS' };

die "PG_ROOT not found in environment.\n" unless $ENV{PG_ROOT};
do "$ENV{PG_ROOT}/t/build_PG_envir.pl";

loadMacros('MathObjects.pl');

Context('Numeric');

sub check_answer {
	my ($student, %options) = @_;
	return List(1, 2)->cmp(showHints => 1, showLengthHints => 0, %options)->evaluate($student);
}

subtest 'The default checker omits per entry messages when every entry is wrong' => sub {
	my $result = check_answer('3, 4');
	is $result->{score},       0,  'the score is zero';
	is $result->{ans_message}, '', 'there is no message';

	is check_answer('1, 4')->{ans_message}, 'Your second number is incorrect',
		'the message is shown when some entry is correct';
};

subtest 'A custom list_checker keeps its messages when the score is zero' => sub {
	my $result = check_answer('3, 4', list_checker => sub { return (0, 'Your answer is incorrect') });
	is $result->{score},       0,                          'the score is zero';
	is $result->{ans_message}, 'Your answer is incorrect', 'the message is shown';
};

subtest 'A custom checker for the entries keeps its messages when the score is zero' => sub {
	my $result = check_answer('3', checker => sub { Value->Error('Your answer is incorrect') });
	is $result->{score},       0,                          'the score is zero';
	is $result->{ans_message}, 'Your answer is incorrect', 'the message is shown';
};

subtest 'A custom list_checker that calls the default comparison' => sub {
	my $result = check_answer(
		'3, 4',
		list_checker => sub {
			my ($correct, $student, $ans, $value) = @_;
			my ($score, @errors) = $ans->{correct_value}->cmp_list_compare($correct, $student, $ans, $value);
			return ($score, @errors, 'Check your signs');
		}
	);
	is $result->{ans_message}, 'Check your signs', 'the default per entry messages are still omitted';
};

done_testing();
