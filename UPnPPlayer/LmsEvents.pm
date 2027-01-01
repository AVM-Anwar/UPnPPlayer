package Plugins::UPnPPlayer::LmsEvents;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# Listens to LMS events for the target player (track start, play, pause, stop, seek, volume) and keeps the plugin's state
# in step with LMS, then decides which events go to controllers and when.

use strict;
use warnings;

use Time::HiRes ();

use Slim::Utils::Log;
use Slim::Utils::Timers;
use Slim::Control::Request;

use Plugins::UPnPPlayer::State;
use Plugins::UPnPPlayer::GENA;
use Plugins::UPnPPlayer::OpenHome;

my $log = logger('plugin.upnpplayer');

use constant {
	SLOW_MS        => 50,
};

my $subscribed;

our $VOLUME_FROM;
our $IN_ACTION;
my $PENDING = 0;

# subscribes to LMS player events
sub init {
	return if $subscribed++;
	Slim::Control::Request::subscribe(\&_onEvent, [[ 'play', 'pause', 'stop', 'playlist', 'mixer', 'time' ]]);
	$log->info('subscribed to LMS player events');
}

# unsubscribes from LMS events
sub shutdown {
	return unless $subscribed;
	Slim::Control::Request::unsubscribe(\&_onEvent);
	$subscribed = 0;
}

# nothing to do (kept for callers)
sub flush { }

# handles an LMS event for the target player, then sends what it changed
sub _onEvent {
	my $request = shift;

	# only events for the target player, not caused by the plugin's own commands, while running
	return if $Plugins::UPnPPlayer::State::BUSY;

	my $client = $request->client or return;
	return unless Plugins::UPnPPlayer::State::isTarget($client);
	return unless Plugins::UPnPPlayer::Renderer::running();

	my $t0 = Time::HiRes::time();

	my ($event, $sub) = split(' ', $request->getRequestString, 3);
	# handle it, then release waiting replies, held events, OpenHome changes and a due announcement
	handle($client, $event // '', $sub // '');
	@Plugins::UPnPPlayer::State::S{qw(newTrack startAt)} = (0, 0) if Plugins::UPnPPlayer::State::audible($client);
	Plugins::UPnPPlayer::AVTransport::checkAudible($client);
	sendPending();
	Plugins::UPnPPlayer::OpenHome::flush();
	Plugins::UPnPPlayer::SSDP::playbackChanged();

	my $ms = (Time::HiRes::time() - $t0) * 1000;
	$log->warn(sprintf('slow LMS event handler (%.0f ms, event loop was blocked): %s %s', $ms, $event // '', $sub // ''))
		if $ms > SLOW_MS;
}

# follows a track change made by LMS (gapless advance or outside control)
sub syncLive {
	my ($client, $why) = @_;

	my $s    = \%Plugins::UPnPPlayer::State::S;
	my $mode = Plugins::UPnPPlayer::State::liveMode($client);
	return 0 unless $s->{owned} && $mode ne 'stop';

	my $url = Plugins::UPnPPlayer::State::liveUrl($client);
	return 0 unless length $url;

	# the same address queued as the next track: seen by LMS's playlist index moving on
	my $i   = Plugins::UPnPPlayer::State::liveIndex($client);
	my $was = $s->{index};
	$s->{index} = $i;
	if ($url eq $s->{currentUri}) {
		return 0 unless defined $was && $i > $was && $s->{nextUri} eq $url;
	}

	my ($rekeyFrom, $advanced);
	# the queued next track is now playing: gapless advance
	if (length $s->{nextUri}) {
		$log->info("native gapless advance detected$why: now playing queued next track $url");
		$rekeyFrom = $s->{nextUri};
		$s->{currentUri} = $url;
		$s->{currentTrack}++;
		$s->{nextUri} = '';
		$advanced = 1;
	}
	# a track started by something else: follow it
	else {
		$log->info("playlist changed outside of UPnP control$why, resyncing to $url");
		$rekeyFrom = $s->{currentUri};
		$s->{currentUri} = $url;
		$s->{nextUri}    = '';
	}

	Plugins::UPnPPlayer::State::rekeyMeta($rekeyFrom, $url) unless Plugins::UPnPPlayer::State::getMeta($url);
	Plugins::UPnPPlayer::OpenHome::onAdvance($client) if $advanced;
	return 1;
}

# catches up on a track change when a controller asks for status
sub syncOnQuery {
	my ($client) = @_;
	return unless $client && Plugins::UPnPPlayer::State::isTarget($client);
	return unless syncLive($client, ' (on control point query)');
	Plugins::UPnPPlayer::AVTransport::started($client);
	_notify(Plugins::UPnPPlayer::State::liveMode($client));
}

# acts on one LMS event: track start, stop, pause, seek, volume
sub handle {
	my ($client, $event, $sub) = @_;

	my $mode = Plugins::UPnPPlayer::State::liveMode($client);

	# a track loaded while paused: over once LMS plays, or when someone stops it
	my $s = \%Plugins::UPnPPlayer::State::S;
	$s->{held} = 0 if $mode ne 'stop';
	Plugins::UPnPPlayer::State::endHold() if $s->{held} && $event eq 'stop';

	syncLive($client, '');

	Plugins::UPnPPlayer::OpenHome::onLmsEvent($client, $event, $sub, $mode);

	# a seek: mark it while playing; queue the next track if due
	if ($event eq 'time') {
		_onSeek($client) if $sub ne 'resync' && $mode eq 'play';
		Plugins::UPnPPlayer::AVTransport::armNext($client);
		return;
	}

	# any other event ends a seek
	_endPulseEarly($client, $mode);

	# track started, playback ended, or paused/resumed: tell controllers
	if ($event eq 'playlist') {
		if ($sub eq 'newsong') {
			Plugins::UPnPPlayer::AVTransport::started($client);
			_notify($mode);
		}
		elsif ($sub eq 'stop' && $mode eq 'stop') { _notify($mode) }
		elsif ($sub eq 'pause') { _notify($mode) }
		return;
	}

	# volume or mute: sent to OpenHome Volume or to RenderingControl subscribers
	if ($event eq 'mixer') {
		my $from = $VOLUME_FROM // (Plugins::UPnPPlayer::GENA::hasOpenHomeSubscriber() ? 'oh' : 'rc');
		undef $VOLUME_FROM;
		if ($from eq 'oh') { Plugins::UPnPPlayer::GENA::notifyAll(av => 0, oh => 1, ohOnly => 'Volume') }
		else               { Plugins::UPnPPlayer::GENA::notifyAll(only => 'RenderingControl', oh => 0) }
		return;
	}

	# play, pause or stop: queue the next track if due and tell controllers
	if ($event eq 'play' || $event eq 'pause' || $event eq 'stop') {
		Plugins::UPnPPlayer::AVTransport::armNext($client);
		_notify($mode);
		return;
	}
}

# sends events to controllers, or holds them until the reply has gone
sub _notify {
	my $mode   = shift;
	my $client = Plugins::UPnPPlayer::State::targetClient();
	Plugins::UPnPPlayer::AVTransport::checkAudible($client);
	# held while a request runs, a seek is on or a reply waits for the audio; sendPending sends it
	if ($IN_ACTION || $Plugins::UPnPPlayer::State::S{seeking} || Plugins::UPnPPlayer::AVTransport::replyWaiting()) { $PENDING = 1; return }
	$PENDING = 0;
	# UPnP AV is never sent TRANSITIONING; OpenHome is sent Buffering
	my $av = $mode ne 'pause' ? 1 : 0;
	$av = 0 if $client && Plugins::UPnPPlayer::State::transportState($client) eq 'TRANSITIONING';
	Plugins::UPnPPlayer::GENA::notifyAll(av => $av, oh => 1);
}

# sends events that were held
sub sendPending {
	return unless $PENDING && !$IN_ACTION;
	my $client = Plugins::UPnPPlayer::State::targetClient() or return;
	_notify(Plugins::UPnPPlayer::State::liveMode($client));
}

# marks a seek in progress
sub beginSeek { _onSeek() }

# marks a seek in progress, unless already marked
sub _onSeek {
	my $s = \%Plugins::UPnPPlayer::State::S;
	return if $s->{seeking};

	# ended by LMS's next event: newsong when the seek plays, stop when it fails; no timer
	$s->{seeking} = 1;
}

# ends the seek mark on LMS's next event and sends the state
sub _endPulseEarly {
	my ($client, $mode) = @_;
	my $s = \%Plugins::UPnPPlayer::State::S;
	return unless $s->{seeking};

	$s->{seeking} = 0;

	_notify($mode);
}

1;
