#!/usr/bin/perl
# detach.pl: start an engine fully detached from the caller, and record its pid and exit status.
#
# Usage: perl detach.pl <pid file> <exit file> <backstop seconds> <command> [args...]
#
# A harness that stops a background command kills that command's whole process tree, and a
# plain setsid child is still in that tree (Claude Code does this at its fixed 2h limit). So the
# engine runs under a small supervisor that is double-forked away from the caller and adopted by
# init: stopping the launcher never stops the engine, and `--attach <tag>` can pick it up.
#
# - The pid file holds the ENGINE's pid (kills and liveness go by it, as before). It is written
#   atomically before this script returns.
# - The supervisor waits on the engine and writes its wait status to the exit file, shell style:
#   the exit code, or 128 + signal (137 for SIGKILL). The file appears only once the engine is gone.
# - The backstop alarm is set in the engine itself, so it fires even when nothing else is alive.
# - stdin, stdout and stderr are inherited from the caller (the launch scripts redirect them).
use strict;
use warnings;
use POSIX qw(setsid :sys_wait_h);

my ($pidfile, $exitfile, $backstop, @cmd) = @ARGV;
die "usage: detach.pl <pid file> <exit file> <backstop> <command...>\n" unless @cmd;
unlink $pidfile, $exitfile;

my $first = fork() // die "fork: $!\n";
if ($first) {
  waitpid($first, 0);
  for (1 .. 100) { exit 0 if -s $pidfile; select(undef, undef, undef, 0.1); }
  die "engine did not start\n";
}
setsid();
my $second = fork() // exit 1;
exit 0 if $second;    # the supervisor is now an orphan, adopted by init

my $engine = fork() // exit 1;
if (!$engine) {
  alarm $backstop;
  exec { $cmd[0] } @cmd or exit 127;
}
open my $pf, '>', "$pidfile.tmp" or exit 1;
print $pf "$engine\n";
close $pf;
rename "$pidfile.tmp", $pidfile;
$SIG{TERM} = sub { kill 'TERM', $engine };
my $status;
while (1) {
  my $r = waitpid($engine, 0);
  if ($r == $engine) { $status = $?; last; }
  if ($r == -1) { $status = -1; last; }
}
# A relaunch under the same tag owns the files now: never stamp its run with this engine's status.
if (open my $cur, '<', $pidfile) { my $now = <$cur> // ''; chomp $now; exit 0 if $now ne '' && $now != $engine; }
my $code = $status == -1 ? 'unknown' : WIFSIGNALED($status) ? 128 + WTERMSIG($status) : WEXITSTATUS($status);
open my $ef, '>', "$exitfile.tmp" or exit 1;
print $ef "$code\n";
close $ef;
rename "$exitfile.tmp", $exitfile;
exit 0;
