package Plugins::UPnPPlayer::LmsEvents;
# © 2026 The Optimization Expert PLT, registration no. 201704000244 (LLP0010370-LGN), trading as AA Audio.
# All rights reserved. Free for personal, non-commercial use.
# LMS events -> resync, seek pulse, NOTIFY decisions.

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
	PULSE_BACKSTOP => 15,
	SLOW_MS        => 50,
};

my $subscribed;

sub init {
	return if $subscribed++;
	Slim::Control::Request::subscribe(\&_onEvent, [[ 'play', 'pause', 'stop', 'playlist', 'mixer', 'time' ]]);
	$log->info('subscribed to LMS player events');
}

sub shutdown {
	return unless $subscribed;
	Slim::Control::Request::unsubscribe(\&_onEvent);
	Slim::Utils::Timers::killTimers(__PACKAGE__, \&_pulseBackstop);
	$subscribed = 0;
}

sub flush { }

sub _onEvent {
	my $request = shift;

	return if $Plugins::UPnPPlayer::State::BUSY;

	my $client = $request->client or return;
	return unless Plugins::UPnPPlayer::State::isTarget($client);
	return unless Plugins::UPnPPlayer::Renderer::running();

	my $t0 = Time::HiRes::time();

	my ($event, $sub) = split(' ', $request->getRequestString, 3);
	handle($client, $event // '', $sub // '');

	my $ms = (Time::HiRes::time() - $t0) * 1000;
	$log->warn(sprintf('slow LMS event handler (%.0f ms, event loop was blocked): %s %s', $ms, $event // '', $sub // ''))
		if $ms > SLOW_MS;
}

sub handle {
	my ($client, $event, $sub) = @_;

	my $s    = \%Plugins::UPnPPlayer::State::S;
	my $mode = Plugins::UPnPPlayer::State::liveMode($client);
	my $url  = Plugins::UPnPPlayer::State::liveUrl($client);

	if ($s->{owned}) {
		my ($rekeyFrom, $advanced);
		if (length $url && $url ne $s->{currentUri} && $mode ne 'stop') {
			if (length $s->{nextUri}) {
				$log->info("native gapless advance detected: now playing queued next track $url");
				$rekeyFrom = $s->{nextUri};
				$s->{currentUri} = $url;
				$s->{currentTrack}++;
				$s->{nextUri} = '';
				$advanced = 1;
			}
			else {
				$log->info("playlist changed outside of UPnP control, resyncing to $url");
				$rekeyFrom = $s->{currentUri};
				$s->{currentUri} = $url;
				$s->{nextUri}    = '';
			}
		}

		Plugins::UPnPPlayer::State::rekeyMeta($rekeyFrom, $url) if defined $rekeyFrom;

		Plugins::UPnPPlayer::OpenHome::onAdvance($client) if $advanced;
	}

	Plugins::UPnPPlayer::OpenHome::onLmsEvent($client, $event, $sub, $mode);

	if ($event eq 'time') {
		_onSeek($client) unless $sub eq 'resync';
		return;
	}

	_endPulseEarly($client, $mode);

	if ($event eq 'playlist') {
		if ($sub eq 'newsong') {
			Plugins::UPnPPlayer::AVTransport::started($client);
			_notify($mode);
		}
		elsif ($sub eq 'stop' && $mode eq 'stop') { _notify($mode) }
		return;
	}

	if ($event eq 'mixer') {
		Plugins::UPnPPlayer::GENA::notifyAll(only => 'RenderingControl', oh => 1, ohOnly => 'Volume');
		return;
	}

	if ($event eq 'play' || $event eq 'pause' || $event eq 'stop') {
		_notify($mode);
		return;
	}
}

sub _notify {
	my $mode = shift;
	Plugins::UPnPPlayer::GENA::notifyAll(av => ($mode ne 'pause' ? 1 : 0), oh => 1);
}

sub beginSeek { _onSeek() }

sub _onSeek {
	my $s = \%Plugins::UPnPPlayer::State::S;
	return if $s->{seeking};

	$s->{seeking} = 1;
	Slim::Utils::Timers::killTimers(__PACKAGE__, \&_pulseBackstop);
	Slim::Utils::Timers::setTimer(__PACKAGE__, Time::HiRes::time() + PULSE_BACKSTOP, \&_pulseBackstop);
}

sub _endPulseEarly {
	my ($client, $mode) = @_;
	my $s = \%Plugins::UPnPPlayer::State::S;
	return unless $s->{seeking};

	$s->{seeking} = 0;
	Slim::Utils::Timers::killTimers(__PACKAGE__, \&_pulseBackstop);

	_notify($mode);
}

sub _pulseBackstop {
	my $s = \%Plugins::UPnPPlayer::State::S;
	return unless $s->{seeking};

	$s->{seeking} = 0;
	$log->info('seek pulse ended by backstop (no confirming LMS event arrived)');

	my $client = Plugins::UPnPPlayer::State::targetClient() or return;
	_notify(Plugins::UPnPPlayer::State::liveMode($client));
}

1;
