package Plugins::UPnPPlayer::Renderer;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# Starts and stops the renderer as a whole (web server, OpenHome, discovery) once the target player has connected.
# Restarts it when a setting or the LAN address changes; other players connecting or leaving do not stop it.

use strict;
use warnings;

use IO::Handle;
use Socket qw(PF_INET SOCK_DGRAM SOCK_RAW inet_aton inet_ntoa pack_sockaddr_in unpack_sockaddr_in);
use Time::HiRes ();

use Slim::Networking::IO::Select;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;
use Slim::Utils::Network;
use Slim::Control::Request;

use Plugins::UPnPPlayer::State;
use Plugins::UPnPPlayer::HTTPServer;
use Plugins::UPnPPlayer::SSDP;
use Plugins::UPnPPlayer::GENA;
use Plugins::UPnPPlayer::OpenHome;
use Plugins::UPnPPlayer::LmsEvents;

my $log   = logger('plugin.upnpplayer');
my $prefs = preferences('plugin.upnpplayer');

my $running;
my $clientSubscribed;
my $ip = '';
my $netWatch;

# Linux netlink: link, IPv4 address and IPv4 route changes
use constant {
	AF_NETLINK    => 16,
	NETLINK_ROUTE => 0,
	NET_CHANGES   => 0x1 | 0x10 | 0x40,
};

# watches for players connecting
sub init {
	my $class = shift;
	return if $clientSubscribed++;
	Slim::Control::Request::subscribe(\&_onClientEvent, [[ 'client' ]]);
	$log->info('watching LMS client connect events');
}

# starts the renderer when the target player connects
sub _onClientEvent {
	my $request = shift;
	return if $running && !_noNetwork();

	my (undef, $sub) = split(' ', $request->getRequestString, 3);
	return unless defined $sub && ($sub eq 'new' || $sub eq 'reconnect');

	# started before the network was up: a player connecting may mean it is up now
	return refreshAddress() if $running;

	my $client = $request->client or return;
	return unless Plugins::UPnPPlayer::State::resolveTarget();

	$log->info("target player connected ($sub) -- starting UPnP endpoint");
	__PACKAGE__->start;
}

# true while the renderer is running
sub running { return $running ? 1 : 0 }

# LAN IPv4 address to advertise (the setting, else LMS's address)
sub _lanIp {
	my $want = $prefs->get('bindIp');
	return $want if $want && $want =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;

	for my $cand (Slim::Utils::Network::serverAddr(), Slim::Utils::Network::hostAddr()) {
		next unless defined $cand && $cand =~ /^\d{1,3}(?:\.\d{1,3}){3}$/ && $cand ne '0.0.0.0';
		# LMS keeps 127.0.0.1 when it started before the network: look again
		return $cand =~ /^127\./ ? _routeIp() || $cand : $cand;
	}
	return undef;
}

# this computer's address on the default route, undef if there is none (nothing is sent)
sub _routeIp {
	socket(my $s, PF_INET, SOCK_DGRAM, scalar getprotobyname('udp')) or return undef;
	connect($s, pack_sockaddr_in(123, inet_aton('192.43.244.18'))) or return undef;
	my $addr = inet_ntoa((unpack_sockaddr_in(getsockname($s)))[1]);
	return $addr =~ /^(?:0|127|169\.254)\./ ? undef : $addr;
}

# true while the renderer runs on 127.x because there was no network
sub _noNetwork { return $running && $ip =~ /^127\./ && !$prefs->get('bindIp') ? 1 : 0 }

# Linux: the kernel reports network changes on a netlink socket (no polling)
sub _watchNetwork {
	return if $netWatch || $^O ne 'linux';

	my $s;
	if (!socket($s, AF_NETLINK, SOCK_RAW, NETLINK_ROUTE) || !bind($s, pack('SSLL', AF_NETLINK, 0, 0, NET_CHANGES))) {
		$log->warn("Could not watch for the network: $!");
		return;
	}
	$s->blocking(0);
	$netWatch = $s;
	Slim::Networking::IO::Select::addRead($netWatch, \&_onNetworkChange);
}

# stops watching for network changes
sub _unwatchNetwork {
	return unless $netWatch;
	Slim::Networking::IO::Select::removeRead($netWatch);
	close($netWatch);
	undef $netWatch;
}

# the kernel reported a change: read the messages, then restart if there is a LAN address now
sub _onNetworkChange {
	my $s = shift;
	1 while sysread($s, my $buf, 8192);
	refreshAddress();
}

# starts HTTP, OpenHome and SSDP for the target player
sub start {
	my $class = shift;
	return 1 if $running;

	# no target player yet: starts later, when it connects
	if (!Plugins::UPnPPlayer::State::resolveTarget()) {
		$log->info('No target player connected yet -- not advertising (starts automatically once it connects; '
			. 'with several players connected and none on this machine, pick one in the plugin settings)');
		return 0;
	}

	# the LAN address to advertise
	$ip = _lanIp();
	if (!$ip) {
		$log->error('Could not determine this server\'s LAN IPv4 address -- set "Advertise IP" in the plugin settings');
		return 0;
	}

	my $httpPort  = $prefs->get('httpPort')  || 8200;
	my $eventPort = $prefs->get('eventPort') || 8201;
	my $openHome  = $prefs->get('openHome') ? 1 : 0;

	# start the web server, OpenHome and discovery; undo what started if one fails
	Plugins::UPnPPlayer::State::resetState();

	if (!Plugins::UPnPPlayer::HTTPServer->start(
		ip => $ip, httpPort => $httpPort, eventPort => $eventPort, imagesDir => _imagesDir(),
	)) {
		Plugins::UPnPPlayer::HTTPServer->stop;
		return 0;
	}

	Plugins::UPnPPlayer::OpenHome::start();

	if (!Plugins::UPnPPlayer::SSDP->start(ip => $ip, httpPort => $httpPort, openHome => $openHome)) {
		Plugins::UPnPPlayer::OpenHome::stop();
		Plugins::UPnPPlayer::HTTPServer->stop;
		return 0;
	}

	$running = 1;
	$log->info(sprintf('UPnP endpoint running: "%s" target=%s http=%s:%d events=%d openhome=%s',
		$prefs->get('friendlyName'), Plugins::UPnPPlayer::State::targetMac(), $ip, $httpPort, $eventPort,
		$openHome ? 'on' : 'off'));

	# no network yet: restart on the LAN address once there is one
	if (_noNetwork()) {
		$log->warn("no network yet, running on $ip until there is a LAN address");
		_watchNetwork();
		refreshAddress();
	}
	return $running;
}

# stops SSDP, HTTP, events and OpenHome; the playlist is cleared only if the setting asks
sub stop {
	my $class = shift;
	return unless $running;
	$running = 0;

	_unwatchNetwork();
	Plugins::UPnPPlayer::SSDP->stop;
	Plugins::UPnPPlayer::LmsEvents::flush();
	Plugins::UPnPPlayer::HTTPServer->stop;
	Plugins::UPnPPlayer::GENA::shutdown();
	Plugins::UPnPPlayer::OpenHome::stop();
	Plugins::UPnPPlayer::State::releaseIfOwned('endpoint stopping');
	Plugins::UPnPPlayer::State::resetState();

	$log->info('UPnP endpoint stopped');
}

# stops and starts the renderer
sub restart {
	my $class = shift;
	$class->stop;
	$class->start;
}

# while the settings page saves, a restart is noted and done once afterwards (restartIfNoted)
our $SAVING;
my $restartNoted;

# restarts at once, or after the settings page has saved
sub scheduleRestart {
	my $class = shift;
	if ($SAVING) { $restartNoted = 1; return }
	$class->restart;
}

# restarts once if a setting changed during the save
sub restartIfNoted {
	my $class = shift;
	return unless $restartNoted;
	$restartNoted = 0;
	$class->restart;
}

# restarts on the new address if the LAN address has changed
sub refreshAddress {
	return 0 unless $running;
	my $now = _lanIp() or return 0;
	return 0 if $now eq $ip;

	$log->warn("LAN address changed ($ip -> $now) -- restarting the UPnP endpoint on the new address");
	__PACKAGE__->restart;
	return 1;
}

# folder of the plugin's images
sub _imagesDir {
	my $base = $INC{'Plugins/UPnPPlayer/Renderer.pm'} or return undef;
	$base =~ s{[^/\\]+$}{images};
	return $base;
}

# stops watching players and stops the renderer
sub shutdown {
	my $class = shift;
	$restartNoted = 0;
	if ($clientSubscribed) {
		Slim::Control::Request::unsubscribe(\&_onClientEvent);
		$clientSubscribed = 0;
	}
	$class->stop;
}

1;
