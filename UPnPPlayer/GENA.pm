package Plugins::UPnPPlayer::GENA;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# Event subscriptions: controllers subscribe to services and are sent NOTIFY messages when playback, track or volume change.
# One controller at a time (a new one replaces the old one); JPLAY gets its first event before its SUBSCRIBE reply.

use strict;
use warnings;

use Time::HiRes ();

use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;
use Slim::Networking::SimpleAsyncHTTP;

use Plugins::UPnPPlayer::Util qw(xmlEscape generateUuid);
use Plugins::UPnPPlayer::State;
use Plugins::UPnPPlayer::Descriptions;
use Plugins::UPnPPlayer::AVTransport;
use Plugins::UPnPPlayer::RenderingControl;
use Plugins::UPnPPlayer::OpenHome;

my $log   = logger('plugin.upnpplayer');
my $prefs = preferences('plugin.upnpplayer');

use constant {
	TIMEOUT        => 1800,
	STALE          => 86400,
	NOTIFY_TIMEOUT => 5,
};

my %AV = (AVTransport => 1, RenderingControl => 1);

my %SUBS;

# true for an OpenHome service
sub _isOh { return Plugins::UPnPPlayer::Descriptions::isOpenHome($_[0]) }

# true for a service that can be subscribed to
sub _known {
	my $service = shift;
	return 1 if $AV{$service} || $service eq 'ConnectionManager';
	return _isOh($service) && $prefs->get('openHome') ? 1 : 0;
}

# true for a service that sends events
sub _evented { return $AV{ $_[0] } || _isOh($_[0]) ? 1 : 0 }

# true for JPLAY (by its user agent or its /Event callback)
sub _isJplay {
	my ($ua, $url) = @_;
	return 1 if defined $ua && $ua =~ /jplay/i;
	my ($path) = $url =~ m{^https?://[^/]+(/[^?#]*)?};
	return defined $path && $path eq '/Event' ? 1 : 0;
}

# host of a callback address
sub _host {
	my ($h) = $_[0] =~ m{^https?://(\[[^\]]+\]|[^/:]+)}i;
	return lc($h // '');
}

# SUBSCRIBE, renewal and UNSUBSCRIBE; a new controller replaces the old ones
sub handle {
	my ($c, $req, $method, $service) = @_;

	my $respond = \&Plugins::UPnPPlayer::HTTPServer::respond;

	return $respond->($c, 404, {}, '') unless _known($service);

	_purgeStale();

	my $h = $req->{h};
	main::INFOLOG && $log->is_info && $log->info("GENA $method $service from $c->{peer}");

	# UNSUBSCRIBE: remove it; the playlist is released when the last subscriber goes
	if ($method eq 'UNSUBSCRIBE') {
		my $sid = $h->{sid};
		return $respond->($c, 412, {}, '') unless $sid && $SUBS{$sid};

		_remove($sid);
		$log->info("GENA UNSUBSCRIBE: SID=$sid");
		$respond->($c, 200, {}, '');

		if (!grep { _evented($_->{service}) } values %SUBS) {
			$log->info('last GENA subscriber disconnected');
			Plugins::UPnPPlayer::State::releaseIfOwned('last subscriber disconnected');
		}
		return;
	}

	# renewal of an existing subscription
	if (my $sid = $h->{sid}) {
		my $sub = $SUBS{$sid} or return $respond->($c, 412, {}, '');
		$sub->{expires} = time() + TIMEOUT;
		return $respond->($c, 200, { SID => $sid, TIMEOUT => 'Second-' . TIMEOUT }, '');
	}

	# a new subscription needs NT upnp:event and a callback address
	return $respond->($c, 412, {}, '') if defined $h->{nt} && lc($h->{nt}) ne 'upnp:event';

	my ($url) = ($h->{callback} // '') =~ /<(https?:\/\/[^>]+)>/i;
	return $respond->($c, 412, {}, '') unless $url;

	# JPLAY is told apart by its user agent or callback
	my $ua    = $h->{'user-agent'} // '';
	my $jplay = !_isOh($service) && _isJplay($ua, $url);
	my $host  = _host($url);

	# a new controller replaces every other controller's subscriptions, and its own old one for this service
	my %dropped;
	for my $sid (keys %SUBS) {
		my $s = $SUBS{$sid};
		if (_host($s->{url}) ne $host) {
			$dropped{ _host($s->{url}) }++;
			_remove($sid);
		}
		elsif ($s->{service} eq $service && $s->{url} eq $url) {
			$log->info("SUBSCRIBE replaces $service SID=$sid (same callback $url)");
			_remove($sid);
		}
	}
	$log->info("new controller $host takes over: dropped $dropped{$_} subscription(s) of $_") for sort keys %dropped;

	# record the new subscription
	my $sid = 'uuid:' . generateUuid();
	my $sub = $SUBS{$sid} = {
		sid      => $sid,
		url      => $url,
		service  => $service,
		seq      => 0,
		expires  => time() + TIMEOUT,
		busy     => 0,
		failures => 0,
		standard => $jplay ? 0 : 1,
		last     => '',
	};

	$log->info("GENA SUBSCRIBE accepted: $service SID=$sid callback=$url user-agent=\"$ua\" eventing="
		. ($jplay ? 'JPLAY-compatible' : 'standard'));

	my %ok = (SID => $sid, TIMEOUT => 'Second-' . TIMEOUT);

	# a service without events: reply only
	if (!_evented($service)) {
		return $respond->($c, 200, \%ok, '');
	}

	# standard controllers: reply, then the first event
	if (!$jplay) {
		# the first event goes once the SUBSCRIBE reply (with its SID) has been written out - no timer
		$c->{onSent} = sub { _firstEvent($sub) };
		$respond->($c, 200, \%ok, '');
		return;
	}

	my $client = Plugins::UPnPPlayer::State::targetClient()
		or return $respond->($c, 200, \%ok, '');

	# JPLAY: the SUBSCRIBE reply is held until the first NOTIFY has finished; no timer
	$sub->{held} = $c;
	_enqueue($sub, _body($sub, $client), \&_releaseHeld);
}

# sends the first event to a new subscriber
sub _firstEvent {
	my $sub = shift;
	return unless $SUBS{ $sub->{sid} };
	my $client = Plugins::UPnPPlayer::State::targetClient() or return;
	my $body = _body($sub, $client);
	$sub->{last} = $body;
	_enqueue($sub, $body);
}

# sends JPLAY's held SUBSCRIBE reply
sub _releaseHeld {
	my $sub = shift;
	my $c = delete $sub->{held} or return;
	Plugins::UPnPPlayer::HTTPServer::respond($c, 200,
		{ SID => $sub->{sid}, TIMEOUT => 'Second-' . TIMEOUT }, '');
}

# removes a subscription
sub _remove {
	my $sid = shift;
	my $sub = delete $SUBS{$sid} or return;
	_releaseHeld($sub) if $sub->{held};
}

# drops subscriptions expired for over a day
sub _purgeStale {
	my $now = time();
	for my $sid (keys %SUBS) {
		next if $SUBS{$sid}{expires} + STALE > $now;
		$log->info("GENA: dropping stale subscription $sid ($SUBS{$sid}{service})");
		_remove($sid);
	}
}

# number of subscriptions
sub subscriberCount { return scalar keys %SUBS }

# true if any OpenHome service is subscribed
sub hasOpenHomeSubscriber {
	for (values %SUBS) { return 1 if _isOh($_->{service}) }
	return 0;
}

# sends the current state to subscribers (OpenHome only when it changed)
sub notifyAll {
	my %opt = @_;
	return unless %SUBS;
	my $client = Plugins::UPnPPlayer::State::targetClient() or return;

	my $av = exists $opt{av} ? $opt{av} : 1;

	my (%state, %body);
	# each subscriber this call is for; one body is built per service and eventing style
	for my $sid (sort keys %SUBS) {
		my $sub = $SUBS{$sid};
		my $svc = $sub->{service};

		# OpenHome services if asked (or only the one named); UPnP AV likewise
		if (_isOh($svc)) {
			next unless $opt{oh};
			next if $opt{ohOnly} && $svc ne $opt{ohOnly};
		}
		else {
			next unless $av && $AV{$svc};
			next if $opt{only} && $svc ne $opt{only};
		}

		my $b = $body{"$svc/$sub->{standard}"} //= _body($sub, $client, \%state);

		# OpenHome: not sent again when nothing changed
		if (_isOh($svc)) {
			next if $sub->{last} eq $b;
			$sub->{last} = $b;
		}
		_enqueue($sub, $b);
	}

	main::DEBUGLOG && $log->is_debug && $log->debug('notifyAll: ' . scalar(keys %SUBS) . ' subscriber(s)');
}

# state variables of a service
sub _stateFor {
	my ($service, $client) = @_;
	return Plugins::UPnPPlayer::AVTransport::currentStateForEventing($client)      if $service eq 'AVTransport';
	return Plugins::UPnPPlayer::RenderingControl::currentStateForEventing($client) if $service eq 'RenderingControl';
	return Plugins::UPnPPlayer::OpenHome::stateForEventing($service, $client);
}

# event body for a subscriber (OpenHome properties or UPnP AV LastChange)
sub _body {
	my ($sub, $client, $cache) = @_;
	my $service = $sub->{service};

	my $state = ($cache && $cache->{$service}) || _stateFor($service, $client);
	$cache->{$service} = $state if $cache;

	# OpenHome: one property per variable
	if (_isOh($service)) {
		my $props = '';
		for (my $i = 0; $i < @$state; $i += 2) {
			my $v = $state->[$i + 1];
			$props .= "<e:property><$state->[$i]>" . (ref $v ? $$v : xmlEscape($v)) . "</$state->[$i]></e:property>";
		}
		return '<?xml version="1.0"?><e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0">' . $props . '</e:propertyset>';
	}

	# UPnP AV: all variables in one LastChange (JPLAY style: no channel, no extra variables)
	my $std = $sub->{standard};
	my $rcs = $std && $service eq 'RenderingControl';
	my $ch  = $rcs ? ' channel="Master"' : '';

	my $vars = '';
	for (my $i = 0; $i < @$state; $i += 2) {
		$vars .= qq{<$state->[$i]$ch val="} . xmlEscape($state->[$i + 1]) . qq{"/>};
	}
	$vars .= '<TransportStatus val="OK"/><TransportPlaySpeed val="1"/>' if $std && $service eq 'AVTransport';

	my $ns = $rcs ? 'urn:schemas-upnp-org:metadata-1-0/RCS/' : 'urn:schemas-upnp-org:metadata-1-0/AVT/';
	my $lastChange = qq{<Event xmlns="$ns"><InstanceID val="0">$vars</InstanceID></Event>};

	return '<?xml version="1.0"?>'
		. '<e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0">'
		. '<e:property><LastChange>' . xmlEscape($lastChange) . '</LastChange></e:property>'
		. '</e:propertyset>';
}

# sends an event, or keeps the latest one while another is on its way
sub _enqueue {
	my ($sub, $body, $done) = @_;

	if ($sub->{busy}) {
		$sub->{pending} = [ $body, $done ];
		return;
	}
	_send($sub, $body, $done);
}

# sends one NOTIFY, then any event that was waiting
sub _send {
	my ($sub, $body, $done) = @_;

	$sub->{busy} = 1;
	my $seq = $sub->{seq}++;
	$sub->{seq} = 1 if $sub->{seq} > 4294967295;

	# when done: free the subscriber and send any event that was waiting
	my $finish = sub {
		$sub->{busy} = 0;
		$done->($sub) if $done;
		if (my $p = delete $sub->{pending}) {
			_send($sub, @$p) if $SUBS{ $sub->{sid} };
		}
	};

	utf8::encode($body);

	my @headers = (
		'NT'           => 'upnp:event',
		'NTS'          => 'upnp:propchange',
		'SID'          => $sub->{sid},
		'SEQ'          => $seq,
		'Content-Type' => 'text/xml; charset="utf-8"',
	);

	# send the NOTIFY without blocking LMS
	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			# delivered: log it if it works again after failures
			if ($sub->{failures}) {
				$log->info("GENA NOTIFY to SID=$sub->{sid} answered again after $sub->{failures} failed");
				$sub->{failures} = 0;
			}
			main::DEBUGLOG && $log->is_debug
				&& $log->debug("GENA NOTIFY delivered: SID=$sub->{sid} seq=$seq service=$sub->{service}");
			$finish->();
		},
		sub {
			my ($http, $error) = @_;

			# failed: log the first failure only; drop the subscription if it has also expired
			if (!$sub->{failures}++) {
				$log->warn("GENA NOTIFY failed: SID=$sub->{sid} seq=$seq: " . ($error || 'unknown error')
					. ' (further failures to it are counted, not logged)');
			}

			if ($sub->{expires} < time() && $SUBS{ $sub->{sid} }) {
				$log->info("GENA: dropping expired, unreachable subscription SID=$sub->{sid} ($sub->{failures} NOTIFY(s) failed)");
				delete $sub->{pending};
				_remove($sub->{sid});
			}
			$finish->();
		},
		{ Timeout => NOTIFY_TIMEOUT },
	)->_createHTTPRequest('NOTIFY', $sub->{url}, @headers, $body);
}

# drops all subscriptions
sub shutdown {
	delete $_->{held} for values %SUBS;
	%SUBS = ();
}

1;
