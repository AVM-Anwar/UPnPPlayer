package Plugins::UPnPPlayer::Util;
# © 2026 The Optimization Expert PLT, registration no. 201704000244 (LLP0010370-LGN), trading as AA Audio.
# All rights reserved. Free for personal, non-commercial use.
# Helpers. Request parsing works on UTF-8 bytes; decode only small fields (faster).

use strict;
use warnings;

use Encode ();
use Exporter 'import';

our @EXPORT_OK = qw(
	isWindows xmlEscape xmlUnescape decodeText hmsToSeconds secondsToHms upnpTimeToSeconds
	parseSoapArgs extractElement extractAttr
	soapFault httpDate generateUuid toBool
);

sub isWindows {
	return defined(&main::ISWINDOWS) ? (main::ISWINDOWS() ? 1 : 0) : ($^O eq 'MSWin32' ? 1 : 0);
}

sub xmlEscape {
	my $s = shift;
	return '' unless defined $s;
	return $s unless $s =~ tr/&<>"//;
	$s =~ s/&/&amp;/g;
	$s =~ s/</&lt;/g;
	$s =~ s/>/&gt;/g;
	$s =~ s/"/&quot;/g;
	return $s;
}

sub xmlUnescape {
	my $s = shift;
	return '' unless defined $s;
	return $s unless index($s, '&') >= 0;

	if (index($s, '&#') >= 0) {
		my $chars = utf8::is_utf8($s);
		$s =~ s/&#x([0-9a-fA-F]+);/_chr(hex($1), $chars)/ge;
		$s =~ s/&#([0-9]+);/_chr($1, $chars)/ge;
	}
	$s =~ s/&lt;/</g;
	$s =~ s/&gt;/>/g;
	$s =~ s/&quot;/"/g;
	$s =~ s/&apos;/'/g;
	$s =~ s/&amp;/&/g;
	return $s;
}

sub _chr {
	my ($n, $asChars) = @_;
	my $c = chr($n > 0x10FFFF ? 0xFFFD : $n);
	utf8::encode($c) unless $asChars;
	return $c;
}

sub decodeText {
	my $b = shift;
	return '' unless defined $b;
	return $b if utf8::is_utf8($b);
	return $b if utf8::decode($b);
	return Encode::decode('UTF-8', $b, Encode::FB_DEFAULT);
}

sub hmsToSeconds {
	my $hms = shift;
	return 0 unless defined $hms && length $hms;
	my ($h, $m, $s) = $hms =~ /^\s*(\d+):(\d+):(\d+(?:\.\d+)?)/ or return 0;
	return $h * 3600 + $m * 60 + int($s);
}

sub upnpTimeToSeconds {
	my $t = shift;
	return undef unless defined $t;
	my ($h, $m, $s, $frac) = $t =~ m{^\s*(\d+):(\d+):(\d+)(?:\.(\d+(?:/\d+)?))?\s*$} or return undef;
	return undef if $m > 59 || $s > 59;
	return $h * 3600 + $m * 60 + $s;
}

sub secondsToHms {
	my $v = shift;
	$v = 0 unless defined $v && $v > 0;
	my $total = int($v + 0.5);
	return sprintf('%d:%02d:%02d', int($total / 3600), int(($total % 3600) / 60), $total % 60);
}

sub toBool {
	my $v = shift;
	return defined $v && $v =~ /^\s*(?:1|true|yes)\s*$/i ? 1 : 0;
}

use constant MAX_ARG => 128 * 1024;

sub parseSoapArgs {
	my %args;
	return \%args unless defined $_[0];

	my $p = 0;
	while (($p = index($_[0], '<', $p)) >= 0) {
		pos($_[0]) = $p + 1;

		if ($_[0] =~ /\G(\w+)\s*(\/?)>/gc) {
			my ($name, $empty) = ($1, $2);
			my $s = pos($_[0]);

			if ($empty) {
				$args{$name} = '';
				$p = $s;
				next;
			}

			my $e = index($_[0], "</$name>", $s);
			if ($e < 0) {
				$p = $s;
				next;
			}

			my $v = substr($_[0], $s, $e - $s);
			if (index($v, '<![CDATA[') >= 0 && $v =~ /^\s*<!\[CDATA\[(.*)\]\]>\s*$/s) {
				$v = xmlEscape($1);
			}
			if (length($v) > MAX_ARG) {
				$v = substr($v, 0, MAX_ARG);
				$v =~ s/&[^;&]{0,10}$//;
			}
			$args{$name} = $v;
			$p = $e + length($name) + 3;
		}
		else {
			$p++;
		}
	}
	return \%args;
}

sub extractElement {
	my ($xml, $name, $from) = @_;
	return (undef, undef) unless defined $xml && length $xml;

	my $open = '<' . $name;
	my $len  = length($name) + 1;
	$from ||= 0;

	while (1) {
		my $p = index($xml, $open, $from);
		return (undef, undef) if $p < 0;

		my $c = substr($xml, $p + $len, 1);
		if ($c eq '>' || $c eq '/' || $c =~ /\s/) {
			my $gt = index($xml, '>', $p + $len);
			return (undef, undef) if $gt < 0;

			my $attrs = substr($xml, $p + $len, $gt - ($p + $len));
			if ($attrs =~ s/\/\s*$//) {
				return ('', $attrs, $gt + 1);
			}

			my $end = index($xml, '</' . $name . '>', $gt + 1);
			return (undef, undef) if $end < 0;

			return (substr($xml, $gt + 1, $end - $gt - 1), $attrs, $end + $len + 2);
		}
		$from = $p + $len;
	}
}

sub extractAttr {
	my ($attrs, $name) = @_;
	return '' unless defined $attrs;
	return $attrs =~ /\b\Q$name\E\s*=\s*"([^"]*)"/ ? xmlUnescape($1)
		: $attrs =~ /\b\Q$name\E\s*=\s*'([^']*)'/ ? xmlUnescape($1) : '';
}

sub soapFault {
	my ($code, $desc) = @_;
	die { code => $code, desc => $desc };
}

sub generateUuid {
	my @chars = split //, '0123456789abcdef';
	my $uuid = '';
	for my $i (0 .. 31) {
		if    ($i == 12) { $uuid .= '4' }
		elsif ($i == 16) { $uuid .= $chars[8 + int(rand(4))] } # 8,9,a,b per spec
		else             { $uuid .= $chars[int(rand(16))] }
		$uuid .= '-' if $i == 7 || $i == 11 || $i == 15 || $i == 19;
	}
	return $uuid;
}

my @DAYS   = qw(Sun Mon Tue Wed Thu Fri Sat);
my @MONTHS = qw(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec);
my ($dateAt, $dateStr) = (0, '');

sub httpDate {
	my $t = shift || time();
	return $dateStr if $t == $dateAt;
	my ($sec, $min, $hour, $mday, $mon, $year, $wday) = gmtime($t);
	$dateAt = $t;
	return $dateStr = sprintf('%s, %02d %s %04d %02d:%02d:%02d GMT',
		$DAYS[$wday], $mday, $MONTHS[$mon], $year + 1900, $hour, $min, $sec);
}

1;
