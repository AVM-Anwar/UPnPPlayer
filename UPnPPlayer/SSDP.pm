package Plugins::UPnPPlayer::SSDP;
# © 2026 The Optimization Expert PLT, registration no. 201704000244 (LLP0010370-LGN), trading as AA Audio.
# All rights reserved. Free for personal, non-commercial use.
# SSDP: M-SEARCH replies, alive/byebye, multicast pinned to the LAN interface.

use strict;
use warnings;

use IO::Socket::INET;
use Time::HiRes ();
use Socket qw(inet_aton inet_ntoa pack_sockaddr_in unpack_sockaddr_in);

use Slim::Networking::IO::Select;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;

use Plugins::UPnPPlayer::Util qw(isWindows);
use Plugins::UPnPPlayer::Descriptions;
use Plugins::UPnPPlayer::State;

my $BSDISH = isWindows() || $^O =~ /^(?:darwin|freebsd|openbsd|netbsd|dragonfly)$/;
my $IP_ADD_MEMBERSHIP = eval { Socket::IP_ADD_MEMBERSHIP() } // ($BSDISH ? 12 : $^O eq 'solaris' ? 19 : 35);
my $IP_MULTICAST_IF   = eval { Socket::IP_MULTICAST_IF()   } // ($BSDISH ? 9  : $^O eq 'solaris' ? 16 : 32);

my $log   = logger('plugin.upnpplayer');
my $prefs = preferences('plugin.upnpplayer');

my $ADDR     = '239.255.255.250';
my $PORT     = 1900;
my $ALIVE    = 840;
my $MAX_AGE  = 1800;
my $DEVTYPE  = 'urn:schemas-upnp-org:device:MediaRenderer:1';
my $SERVER   = 'LMS UPnPPlayer/0.1.11 UPnP/1.0';

my ($sock, $ip, $httpPort, $openHome);
my %seen;

sub _open {
	my %o = (LocalPort => $PORT, Proto => 'udp', ReuseAddr => 1);

	if (!isWindows()) {
		my $s = eval { IO::Socket::INET->new(%o, ReusePort => 1) };
		return $s if $s;
	}
	return IO::Socket::INET->new(%o);
}

sub start {
	my ($class, %a) = @_;
	return 1 if $sock;

	$ip       = $a{ip};
	$PORT     = $a{port} || 1900;
	$httpPort = $a{httpPort};
	$openHome = $a{openHome} ? 1 : 0;
	%seen     = ();

	$sock = _open() or do {
		$log->error("Could not open SSDP socket on UDP $PORT: $! (another UPnP responder in the way?)");
		return 0;
	};
	$sock->blocking(0);

	my $lan = inet_aton($ip);

	my $joined = setsockopt($sock, 0, $IP_ADD_MEMBERSHIP, inet_aton($ADDR) . $lan)
		|| setsockopt($sock, 0, $IP_ADD_MEMBERSHIP, inet_aton($ADDR) . inet_aton('0.0.0.0'));
	$log->warn("Could not join SSDP multicast group: $! -- discovery may not work") unless $joined;

	setsockopt($sock, 0, $IP_MULTICAST_IF, $lan)
		or $log->warn("Could not pin outbound multicast to $ip: $!");

	Slim::Networking::IO::Select::addRead($sock, \&_onData);

	$log->info("SSDP responder on $ADDR:$PORT, advertising LAN IP $ip");

	_notify('ssdp:alive');
	Slim::Utils::Timers::setTimer(__PACKAGE__, Time::HiRes::time() + $ALIVE, \&_alive);

	return 1;
}

sub stop {
	return unless $sock;

	Slim::Utils::Timers::killTimers(__PACKAGE__, \&_alive);
	_notify('ssdp:byebye');

	Slim::Networking::IO::Select::removeRead($sock);
	close($sock);
	undef $sock;
}

sub _alive {
	return unless $sock;
	return if Plugins::UPnPPlayer::Renderer::refreshAddress();
	_notify('ssdp:alive');
	Slim::Utils::Timers::setTimer(__PACKAGE__, Time::HiRes::time() + $ALIVE, \&_alive);
}

sub _location { return "http://$ip:$httpPort/upnpplayer/description.xml" }

sub _announced { return ('upnp:rootdevice', $_[0], $DEVTYPE) }

sub _matches {
	my ($st, $udn) = @_;
	return _announced($udn) if $st eq 'ssdp:all';
	return ($st) if $st eq 'upnp:rootdevice' || $st eq $udn || $st eq $DEVTYPE;

	for my $name (@Plugins::UPnPPlayer::Descriptions::AV_SERVICES,
		($openHome ? @Plugins::UPnPPlayer::Descriptions::OH_SERVICES : ()))
	{
		return ($st) if $st eq Plugins::UPnPPlayer::Descriptions::serviceUrn($name);
	}
	return ();
}

sub _quiet {
	return 0 unless $prefs->get('quietWhilePlaying');
	my $client = Plugins::UPnPPlayer::State::targetClient() or return 0;
	return Plugins::UPnPPlayer::State::liveMode($client) eq 'play' ? 1 : 0;
}

sub _onData {
	my $fh = shift;

	for (1 .. 16) {
		my $data;
		my $peer = $fh->recv($data, 4096) or last;
		next unless defined $data && $data =~ /^M-SEARCH/i;

		my ($st) = $data =~ /^ST:\s*(.+?)\s*$/mi;
		next unless defined $st && length $st;

		my $udn = $prefs->get('udn');
		my @targets = _matches($st, $udn) or next;

		my $quiet = _quiet();
		if (!$quiet) {
			_reply($peer, $_, $udn) for @targets;
		}

		if (main::INFOLOG && $log->is_info) {
			my ($port, $addr) = unpack_sockaddr_in($peer);
			my $key = "$addr $st";
			my $now = time();
			if (($seen{$key} || 0) + 60 <= $now) {
				%seen = () if keys %seen > 256;
				$seen{$key} = $now;
				$log->info('M-SEARCH from ' . inet_ntoa($addr) . ":$port ST=$st -- "
					. ($quiet ? 'dropped (playing)' : 'answered'));
			}
		}
	}
}

sub _reply {
	my ($peer, $st, $udn) = @_;

	my $usn = $st eq $udn ? $udn : $udn . '::' . $st;

	send($sock, join("\r\n",
		'HTTP/1.1 200 OK',
		"CACHE-CONTROL: max-age=$MAX_AGE",
		'EXT:',
		'LOCATION: ' . _location(),
		"SERVER: $SERVER",
		"ST: $st",
		"USN: $usn",
		'', ''
	), 0, $peer);
}

sub _notify {
	my $nts = shift;
	return unless $sock;

	my $udn  = $prefs->get('udn');
	my $dest = pack_sockaddr_in($PORT, inet_aton($ADDR));

	for my $nt (_announced($udn)) {
		my $usn = $nt eq $udn ? $udn : $udn . '::' . $nt;

		my @lines = (
			'NOTIFY * HTTP/1.1',
			"HOST: $ADDR:$PORT",
			"CACHE-CONTROL: max-age=$MAX_AGE",
			"NT: $nt",
			"NTS: $nts",
			"USN: $usn",
			"SERVER: $SERVER",
		);
		push @lines, 'LOCATION: ' . _location() if $nts eq 'ssdp:alive';

		send($sock, join("\r\n", @lines, '', ''), 0, $dest);
	}
}

1;
