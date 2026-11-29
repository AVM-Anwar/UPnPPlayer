package Plugins::UPnPPlayer::AVTransport;
# © 2026 The Optimization Expert PLT, registration no. 201704000244 (LLP0010370-LGN), trading as AA Audio.
# All rights reserved. Free for personal, non-commercial use.
# AVTransport:1 SOAP actions -> LMS commands. State is committed BEFORE commands run (see README).

use strict;
use warnings;

use Time::HiRes ();

use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;
use Slim::Player::Playlist;

use constant START_MAX => 5;

use Plugins::UPnPPlayer::Util qw(xmlUnescape upnpTimeToSeconds secondsToHms soapFault);
use Plugins::UPnPPlayer::State;
use Plugins::UPnPPlayer::Didl;

my $log   = logger('plugin.upnpplayer');
my $prefs = preferences('plugin.upnpplayer');

my %S_ACTIONS = map { $_ => 1 } qw(
	GetDeviceCapabilities GetTransportSettings GetCurrentTransportActions SetPlayMode
);

my %DISPATCH = (
	SetAVTransportURI     => \&_setAVTransportURI,
	SetNextAVTransportURI => \&_setNextAVTransportURI,
	Play                  => \&_play,
	Pause                 => \&_pause,
	Stop                  => \&_stop,
	Seek                  => \&_seek,
	Next                  => \&_next,
	Previous              => \&_previous,
	GetTransportInfo      => \&_getTransportInfo,
	GetPositionInfo       => \&_getPositionInfo,
	GetMediaInfo          => \&_getMediaInfo,
	GetDeviceCapabilities => sub { { PlayMedia => 'NETWORK', RecMedia => 'NOT_IMPLEMENTED', RecQualityModes => 'NOT_IMPLEMENTED' } },
	GetTransportSettings  => sub { { PlayMode => 'NORMAL', RecQualityMode => 'NOT_IMPLEMENTED' } },
	GetCurrentTransportActions => sub { { Actions => 'Play,Stop,Pause,Seek,Next,Previous' } },
	SetPlayMode           => sub { {} },
);

sub handle {
	my ($action, $args) = @_;

	my $fn = $DISPATCH{$action} or soapFault(401, 'Invalid Action');
	return $fn->(undef, $args) if $S_ACTIONS{$action};

	my $client = Plugins::UPnPPlayer::State::targetClient()
		or soapFault(501, 'Action Failed');

	return $fn->($client, $args);
}

sub skipToQueued {
	my ($client) = @_;

	my $s = \%Plugins::UPnPPlayer::State::S;
	return 0 unless length $s->{nextUri};
	return 0 unless Plugins::UPnPPlayer::State::liveMode($client) ne 'stop';
	return 0 unless Plugins::UPnPPlayer::State::queuedIsOurs($client, $s->{nextUri});

	$s->{currentUri} = $s->{nextUri};
	$s->{nextUri}    = '';
	$s->{currentTrack}++;
	$s->{seeking}    = 0;

	$client->execute(['playlist', 'index', '+1']);
	return 1;
}

sub _setAVTransportURI {
	my ($client, $args) = @_;

	my $uri = $args->{CurrentURI};
	soapFault(402, 'Invalid Args') unless defined $uri && length $uri;

	Plugins::UPnPPlayer::OpenHome::onAvTransportUri();

	my $meta = Plugins::UPnPPlayer::Didl::parse(xmlUnescape($args->{CurrentURIMetaData}), $uri);

	my $s    = \%Plugins::UPnPPlayer::State::S;
	my $mode = Plugins::UPnPPlayer::State::liveMode($client);

	if ($s->{owned} && $uri eq $s->{nextUri} && skipToQueued($client)) {
		Plugins::UPnPPlayer::State::setMeta($uri, $meta);
		$s->{numberOfTracks} = 1;
		$log->info("SetAVTransportURI: $uri (title=$meta->{title}) -- the queued track, already loading: no second open");
		return {};
	}

	if ($s->{owned} && $mode eq 'play' && $uri eq $s->{currentUri}
		&& Plugins::UPnPPlayer::State::liveUrl($client) eq $uri && !length $s->{nextUri})
	{
		Plugins::UPnPPlayer::State::setMeta($uri, $meta);
		$log->info("SetAVTransportURI: $uri (title=$meta->{title}) -- already playing: restarted");
		$client->execute(['playlist', 'index', '+0']);
		return {};
	}

	Plugins::UPnPPlayer::State::setMeta($uri, $meta);

	$log->info("SetAVTransportURI: $uri (title=$meta->{title})");

	$s->{owned}          = 1;
	$s->{currentUri}     = $uri;
	$s->{nextUri}        = '';
	$s->{numberOfTracks} = 1;
	$s->{currentTrack}   = 1;
	$s->{seeking}        = 0;
	$s->{starting}       = 1;

	Slim::Utils::Timers::killTimers(__PACKAGE__, \&_startBackstop);
	Slim::Utils::Timers::setTimer(__PACKAGE__, Time::HiRes::time() + START_MAX, \&_startBackstop);

	local $Plugins::UPnPPlayer::State::BUSY = 1;
	$client->execute(['playlist', 'clear']);
	$client->execute(['playlist', 'play', $uri, $meta->{title}]);

	return {};
}

sub started {
	my ($client) = @_;

	my $s = \%Plugins::UPnPPlayer::State::S;
	return unless $s->{starting} && $client;
	return if Plugins::UPnPPlayer::State::liveMode($client) eq 'stop';

	$s->{starting} = 0;
	Slim::Utils::Timers::killTimers(__PACKAGE__, \&_startBackstop);

	return unless $s->{owned} && length $s->{nextUri};
	return if Plugins::UPnPPlayer::State::queuedIsOurs($client, $s->{nextUri});

	$log->info("track started: queuing next $s->{nextUri}");
	local $Plugins::UPnPPlayer::State::BUSY = 1;
	$client->execute(['playlist', 'addtracks', 'listRef', [$s->{nextUri}]]);
}

sub _startBackstop { started(Plugins::UPnPPlayer::State::targetClient()) }

sub _setNextAVTransportURI {
	my ($client, $args) = @_;

	my $s   = \%Plugins::UPnPPlayer::State::S;
	my $old = $s->{nextUri};
	my $uri = $args->{NextURI};

	if (!defined $uri || !length $uri) {
		$log->info('SetNextAVTransportURI: cleared');
		$s->{nextUri}        = '';
		$s->{numberOfTracks} = 1;

		my $q = Plugins::UPnPPlayer::State::queuedIndex($client, $old);
		local $Plugins::UPnPPlayer::State::BUSY = 1;
		$client->execute(['playlist', 'delete', $q]) if $q >= 0;
		return {};
	}

	my $meta = Plugins::UPnPPlayer::Didl::parse(xmlUnescape($args->{NextURIMetaData}), $uri);
	Plugins::UPnPPlayer::State::setMeta($uri, $meta);

	$log->info("SetNextAVTransportURI (gapless queue): $uri (title=$meta->{title})");

	$s->{nextUri}        = $uri;
	$s->{numberOfTracks} = 2;

	if ($s->{starting}) {
		$log->info('current track not started yet: next track is queued when it starts');
		return {};
	}

	my $q = Plugins::UPnPPlayer::State::queuedIndex($client, $old);
	local $Plugins::UPnPPlayer::State::BUSY = 1;

	$client->execute(['playlist', 'delete', $q]) if $q >= 0;
	$client->execute(['playlist', 'addtracks', 'listRef', [$uri]]);

	return {};
}

sub _play {
	my ($client) = @_;
	$client->execute(['play']);
	return {};
}

sub _pause { $_[0]->execute(['pause', 1]);   return {}; }

sub _stop {
	my ($client) = @_;
	Plugins::UPnPPlayer::OpenHome::onUserStop();
	$client->execute(['stop']);
	return {};
}

sub _seek {
	my ($client, $args) = @_;

	my $unit   = $args->{Unit} || 'REL_TIME';
	my $target = $args->{Target};
	my $secs;

	if ($unit eq 'TRACK_NR') {
		soapFault(711, 'Illegal seek target') unless defined $target && $target =~ /^\s*1\s*$/;
		$secs = 0;
	}
	elsif ($unit eq 'REL_TIME' || $unit eq 'ABS_TIME') {
		$secs = upnpTimeToSeconds($target);
		soapFault(711, 'Illegal seek target') unless defined $secs;
	}
	else {
		soapFault(710, 'Seek mode not supported');
	}

	$log->info("Seek $unit $target");

	Plugins::UPnPPlayer::LmsEvents::beginSeek() if Plugins::UPnPPlayer::State::liveMode($client) eq 'play';
	$client->execute(['time', $secs]);
	return {};
}

sub _next {
	my ($client) = @_;

	started($client);

	my $s = \%Plugins::UPnPPlayer::State::S;
	if (length $s->{nextUri}) {
		$s->{currentUri} = $s->{nextUri};
		$s->{nextUri}    = '';
		$s->{currentTrack}++;
	}

	local $Plugins::UPnPPlayer::State::BUSY = 1;
	$client->execute(['playlist', 'index', '+1']);
	return {};
}

sub _previous {
	my ($client) = @_;
	$client->execute(['playlist', 'index', '+0']);
	return {};
}

sub _getTransportInfo {
	my ($client) = @_;
	return {
		CurrentTransportState  => Plugins::UPnPPlayer::State::transportState($client),
		CurrentTransportStatus => 'OK',
		CurrentSpeed           => '1',
	};
}

sub _getPositionInfo {
	my ($client) = @_;

	my $uri  = Plugins::UPnPPlayer::State::currentUri($client);
	my $meta = Plugins::UPnPPlayer::State::getMeta($uri);
	my $pos  = secondsToHms(Plugins::UPnPPlayer::State::livePosition($client));

	return {
		Track         => $Plugins::UPnPPlayer::State::S{currentTrack},
		TrackDuration => secondsToHms(Plugins::UPnPPlayer::State::durationFor($client, $uri)),
		TrackMetaData => Plugins::UPnPPlayer::Didl::build($meta),
		TrackURI      => $uri,
		RelTime       => $pos,
		AbsTime       => $pos,
		RelCount      => 2147483647,
		AbsCount      => 2147483647,
	};
}

sub _getMediaInfo {
	my ($client) = @_;

	my $s       = \%Plugins::UPnPPlayer::State::S;
	my $uri     = Plugins::UPnPPlayer::State::currentUri($client);
	my $next    = $s->{nextUri};
	my $meta    = Plugins::UPnPPlayer::State::getMeta($uri);
	my $dur     = $meta && defined $meta->{duration} ? secondsToHms($meta->{duration}) : '0:00:00';

	return {
		NrTracks           => $s->{numberOfTracks},
		MediaDuration      => $dur,
		CurrentURI         => $uri,
		CurrentURIMetaData => Plugins::UPnPPlayer::Didl::build($meta),
		NextURI            => $next,
		NextURIMetaData    => length $next ? Plugins::UPnPPlayer::Didl::build(Plugins::UPnPPlayer::State::getMeta($next)) : '',
		PlayMedium         => 'NETWORK',
		RecordMedium       => 'NOT_IMPLEMENTED',
		WriteStatus        => 'NOT_IMPLEMENTED',
	};
}

sub currentStateForEventing {
	my $client = shift;
	my $s   = \%Plugins::UPnPPlayer::State::S;
	my $uri = Plugins::UPnPPlayer::State::currentUri($client);
	my $dur = secondsToHms(Plugins::UPnPPlayer::State::durationFor($client, $uri));
	my $pos = secondsToHms(Plugins::UPnPPlayer::State::livePosition($client));

	return [
		TransportState       => Plugins::UPnPPlayer::State::transportState($client),
		AVTransportURI       => $uri,
		CurrentTrackURI      => $uri,
		CurrentTrackMetaData => Plugins::UPnPPlayer::Didl::build(Plugins::UPnPPlayer::State::getMeta($uri)),
		CurrentTrackDuration => $dur,
		CurrentMediaDuration => $dur,
		RelativeTimePosition => $pos,
		AbsoluteTimePosition => $pos,
		NumberOfTracks       => $s->{numberOfTracks},
		CurrentTrack         => $s->{currentTrack},
	];
}

1;
