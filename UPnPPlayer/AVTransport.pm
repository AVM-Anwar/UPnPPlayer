package Plugins::UPnPPlayer::AVTransport;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# UPnP AV transport: plays the track a controller sends on SqueezeLite through LMS, and queues the next one for gapless play.
# Handles Play, Pause, Stop, Seek, Next and Previous (answered once the audio plays) and reports state, track and position.

use strict;
use warnings;

use Time::HiRes ();

use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;
use Slim::Player::Playlist;

use constant AUDIBLE_MAX => 17;

my @WAITING;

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

# answers AVTransport actions for the target player
sub handle {
	my ($action, $args) = @_;

	my $fn = $DISPATCH{$action} or soapFault(401, 'Invalid Action');
	return $fn->(undef, $args) if $S_ACTIONS{$action};

	my $client = Plugins::UPnPPlayer::State::targetClient()
		or soapFault(501, 'Action Failed');

	return $fn->($client, $args);
}

# moves LMS on to the queued next track instead of opening it again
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

# loads a track into LMS without playing it; Play starts it
sub _load {
	my ($client, $uri, $title) = @_;
	my $stopped = Plugins::UPnPPlayer::State::liveMode($client) eq 'stop';
	{
		local $Plugins::UPnPPlayer::State::BUSY = 1;
		$client->execute(['playlist', 'clear']);
		$client->execute(['playlist', 'add', $uri, $title]);
	}
	_tellHeld() if $stopped;
}

# tells controllers about a track loaded while paused (LMS sends no event)
sub _tellHeld { Plugins::UPnPPlayer::LmsEvents::_notify('stop') if $Plugins::UPnPPlayer::State::S{held} }

# sets a new track; while paused or stopped it waits for Play
sub _setAVTransportURI {
	my ($client, $args) = @_;

	my $uri = $args->{CurrentURI};
	soapFault(402, 'Invalid Args') unless defined $uri && length $uri;

	Plugins::UPnPPlayer::OpenHome::onAvTransportUri();

	my $meta = Plugins::UPnPPlayer::Didl::parse(xmlUnescape($args->{CurrentURIMetaData}), $uri);

	my $s    = \%Plugins::UPnPPlayer::State::S;
	my $mode = Plugins::UPnPPlayer::State::liveMode($client);

	# the track already queued as next: move LMS on to it, no second open
	if ($mode eq 'play' && $s->{owned} && $uri eq $s->{nextUri} && skipToQueued($client)) {
		Plugins::UPnPPlayer::State::setMeta($uri, $meta);
		$s->{numberOfTracks} = 1;
		$log->info("SetAVTransportURI: $uri (title=$meta->{title}) -- the queued track, already loading: no second open");
		return {};
	}

	# the same track while it plays: restart it
	if ($s->{owned} && $mode eq 'play' && $uri eq $s->{currentUri}
		&& Plugins::UPnPPlayer::State::liveUrl($client) eq $uri && !length $s->{nextUri})
	{
		Plugins::UPnPPlayer::State::setMeta($uri, $meta);
		$log->info("SetAVTransportURI: $uri (title=$meta->{title}) -- already playing: restarted");
		$s->{newTrack} = 1;
		$client->execute(['playlist', 'index', '+0']);
		return {};
	}

	# a new track: reset the state, then play or load it
	Plugins::UPnPPlayer::State::setMeta($uri, $meta);

	$log->info("SetAVTransportURI: $uri (title=$meta->{title})");

	$s->{owned}          = 1;
	$s->{currentUri}     = $uri;
	$s->{nextUri}        = '';
	$s->{numberOfTracks} = 1;
	$s->{currentTrack}   = 1;
	$s->{seeking}        = 0;
	$s->{starting}       = 1;
	$s->{newTrack}       = 1;
	$s->{held}           = Plugins::UPnPPlayer::State::paused($client);
	$s->{startAt}        = 0;

	if ($mode ne 'play') {
		_load($client, $uri, $meta->{title});
		$log->info($s->{held} ? 'paused: the track waits for Play' : 'stopped: the track waits for Play');
		return {};
	}

	local $Plugins::UPnPPlayer::State::BUSY = 1;
	$client->execute(['playlist', 'clear']);
	$client->execute(['playlist', 'play', $uri, $meta->{title}]);

	return {};
}

# The next track is added to LMS's playlist once the current one is playing (LMS's newsong event), never on a timer.
sub started {
	my ($client) = @_;

	my $s = \%Plugins::UPnPPlayer::State::S;
	return unless $s->{starting} && $client;
	return if Plugins::UPnPPlayer::State::liveMode($client) eq 'stop';

	$s->{starting} = 0;
	armNext($client);
}

# adds the next track to LMS's playlist
sub _queueNext {
	my ($client) = @_;

	my $s = \%Plugins::UPnPPlayer::State::S;
	return unless $s->{owned} && length $s->{nextUri};
	return if Plugins::UPnPPlayer::State::queuedIsOurs($client, $s->{nextUri});

	$log->info(sprintf('queuing next at %.1f s: %s', Plugins::UPnPPlayer::State::livePosition($client), $s->{nextUri}));
	local $Plugins::UPnPPlayer::State::BUSY = 1;
	$client->execute(['playlist', 'addtracks', 'listRef', [$s->{nextUri}]]);
}

# queues the next track if one is set and not queued yet
sub armNext {
	my ($client) = @_;

	my $s = \%Plugins::UPnPPlayer::State::S;
	return unless $client && $s->{owned} && length $s->{nextUri} && !$s->{starting};
	return if Plugins::UPnPPlayer::State::queuedIsOurs($client, $s->{nextUri});

	_queueNext($client);
}

# sets or clears the next track for gapless play
sub _setNextAVTransportURI {
	my ($client, $args) = @_;

	my $s   = \%Plugins::UPnPPlayer::State::S;
	my $old = $s->{nextUri};
	my $uri = $args->{NextURI};

	# empty NextURI: forget the next track and remove it from LMS's playlist
	if (!defined $uri || !length $uri) {
		$log->info('SetNextAVTransportURI: cleared');
		$s->{nextUri}        = '';
		$s->{numberOfTracks} = 1;

		my $q = Plugins::UPnPPlayer::State::queuedIndex($client, $old);
		local $Plugins::UPnPPlayer::State::BUSY = 1;
		$client->execute(['playlist', 'delete', $q]) if $q >= 0;
		return {};
	}

	# a next track: store it with its metadata
	my $meta = Plugins::UPnPPlayer::Didl::parse(xmlUnescape($args->{NextURIMetaData}), $uri);
	Plugins::UPnPPlayer::State::setMeta($uri, $meta);

	$log->info("SetNextAVTransportURI (gapless queue): $uri (title=$meta->{title})");

	$s->{nextUri}        = $uri;
	$s->{numberOfTracks} = 2;

	# current track not playing yet: the next one is added once it plays
	if ($s->{starting}) {
		$log->info('current track not playing yet: next track is added once it plays');
		return {};
	}

	# replace any earlier next track in LMS's playlist with this one
	my $q = Plugins::UPnPPlayer::State::queuedIndex($client, $old);
	if ($q >= 0) {
		local $Plugins::UPnPPlayer::State::BUSY = 1;
		$client->execute(['playlist', 'delete', $q]);
	}
	armNext($client);

	return {};
}

# starts playback; answered once the audio plays
sub _play {
	my ($client) = @_;
	resume($client);
	return _answerOnceAudible($client, 'Play');
}

# plays; a stopped track starts at the position a Seek has set
sub resume {
	my ($client) = @_;

	my $s  = \%Plugins::UPnPPlayer::State::S;
	my $at = $s->{startAt};
	return $client->execute(['play']) if Plugins::UPnPPlayer::State::liveMode($client) ne 'stop';

	Plugins::UPnPPlayer::State::endHold();
	# LMS is on another track now: the position was not meant for it
	return $client->execute(['play']) unless $at && Plugins::UPnPPlayer::State::liveUrl($client) eq $s->{currentUri};

	$s->{startAt}  = $at;
	$s->{newTrack} = 1;
	$client->execute(['playlist', 'index', '+0', 0, 0, { timeOffset => $at }]);
}

# holds the reply until the audio plays (17 s at most); at once if nothing is starting
sub _answerOnceAudible {
	my ($client, $what) = @_;
	return {} if Plugins::UPnPPlayer::State::transportState($client) ne 'TRANSITIONING';

	my $t0 = Time::HiRes::time();
	return sub {
		push @WAITING, { reply => shift, what => $what, t0 => $t0 };
		Slim::Utils::Timers::killTimers(__PACKAGE__, \&_audibleBackstop);
		Slim::Utils::Timers::setTimer(__PACKAGE__, $t0 + AUDIBLE_MAX, \&_audibleBackstop);
	};
}

# number of replies waiting for the audio
sub replyWaiting { scalar @WAITING }

# releases waiting replies once the audio plays or playback has stopped
sub checkAudible {
	my ($client) = @_;
	return unless @WAITING && $client;
	return if Plugins::UPnPPlayer::State::transportState($client) eq 'TRANSITIONING';
	_releaseWaiting(0);
}

# after 17 s: answers waiting replies and sends held events
sub _audibleBackstop { _releaseWaiting(1); Plugins::UPnPPlayer::LmsEvents::sendPending(); Plugins::UPnPPlayer::OpenHome::flush() }

# sends every waiting reply and logs how long it waited
sub _releaseWaiting {
	my ($late) = @_;
	Slim::Utils::Timers::killTimers(__PACKAGE__, \&_audibleBackstop);
	my $now = Time::HiRes::time();
	my $client  = Plugins::UPnPPlayer::State::targetClient();
	my $stopped = !$late && (!$client || Plugins::UPnPPlayer::State::transportState($client) eq 'STOPPED');
	# answer each waiting reply and log why: 17 s passed, playback stopped, or the audio started
	for my $w (splice @WAITING) {
		my $ms = ($now - $w->{t0}) * 1000;
		if ($late) {
			$log->warn("$w->{what} answered before the audio started (still buffering after " . AUDIBLE_MAX . ' s)');
		}
		elsif ($stopped) {
			$log->info(sprintf('%s answered: playback stopped before the audio started (%.0f ms)', $w->{what}, $ms));
		}
		elsif ($ms >= 100) {
			$log->info(sprintf('%s answered once the audio started (%.0f ms)', $w->{what}, $ms));
		}
		$w->{reply}->({});
	}
}

# pauses playback
sub _pause { $_[0]->execute(['pause', 1]);   return {}; }

# stops playback
sub _stop {
	my ($client) = @_;
	Plugins::UPnPPlayer::OpenHome::onUserStop();
	Plugins::UPnPPlayer::State::endHold();
	$client->execute(['stop']);
	return {};
}

# seeks to a time; answered once the audio plays
sub _seek {
	my ($client, $args) = @_;

	my $unit   = $args->{Unit} || 'REL_TIME';
	my $target = $args->{Target};
	my $secs;

	# TRACK_NR 1 is the start of the track
	if ($unit eq 'TRACK_NR') {
		soapFault(711, 'Illegal seek target') unless defined $target && $target =~ /^\s*1\s*$/;
		$secs = 0;
	}
	# a time position
	elsif ($unit eq 'REL_TIME' || $unit eq 'ABS_TIME') {
		$secs = upnpTimeToSeconds($target);
		soapFault(711, 'Illegal seek target') unless defined $secs;
	}
	# any other seek mode is refused
	else {
		soapFault(710, 'Seek mode not supported');
	}

	$log->info("Seek $unit $target");

	# stopped: LMS cannot seek, so the position is kept and Play starts there
	my $s = \%Plugins::UPnPPlayer::State::S;
	if ($s->{owned} && Plugins::UPnPPlayer::State::liveMode($client) eq 'stop') {
		$s->{startAt} = $secs;
		return {};
	}

	# mark the seek while playing, seek in LMS, answer once the audio plays
	Plugins::UPnPPlayer::LmsEvents::beginSeek() if Plugins::UPnPPlayer::State::liveMode($client) eq 'play';
	$client->execute(['time', $secs]);
	return _answerOnceAudible($client, 'Seek');
}

# skips to the next track; stays paused or stopped
sub _next {
	my ($client) = @_;

	my $s      = \%Plugins::UPnPPlayer::State::S;
	my $paused = Plugins::UPnPPlayer::State::paused($client);
	my $mode   = Plugins::UPnPPlayer::State::liveMode($client);

	# the OpenHome playlist is in use: its own Next keeps the place in the list
	if (Plugins::UPnPPlayer::OpenHome::active()) {
		Plugins::UPnPPlayer::OpenHome::nextTrack($client, $mode ne 'play') or soapFault(701, 'Transition not available');
		Plugins::UPnPPlayer::LmsEvents::_notify($mode) if $mode eq 'stop';
		return _answerOnceAudible($client, 'Next');
	}

	# nothing comes next: LMS would go back to the first track
	soapFault(701, 'Transition not available') if $s->{owned} && !length $s->{nextUri};

	if ($s->{owned} && $mode ne 'play') {
		my $uri = $s->{nextUri};
		@$s{qw(currentUri nextUri seeking starting newTrack held startAt)} = ($uri, '', 0, 1, 1, $paused, 0);
		$s->{currentTrack}++;
		_load($client, $uri, (Plugins::UPnPPlayer::State::getMeta($uri) || {})->{title});
		Plugins::UPnPPlayer::LmsEvents::_notify($mode) if $mode eq 'stop';
		$log->info('Next while ' . ($paused ? 'paused' : 'stopped') . ": $uri waits for Play");
		return {};
	}

	# make sure the next track is queued in LMS first
	started($client);
	_queueNext($client);

	# the queued track becomes the current one
	if (length $s->{nextUri}) {
		$s->{currentUri} = $s->{nextUri};
		$s->{nextUri}    = '';
		$s->{currentTrack}++;
	}
	$s->{newTrack} = 1;

	# move LMS on, without its own event being taken for an outside change
	{
		local $Plugins::UPnPPlayer::State::BUSY = 1;
		$client->execute(['playlist', 'index', '+1', $mode eq 'stop' ? (0, 1) : ()]);
	}
	return _answerOnceAudible($client, 'Next');
}

# back to the start of the current track; stays paused or stopped
sub _previous {
	my ($client) = @_;

	my $s      = \%Plugins::UPnPPlayer::State::S;
	my $paused = Plugins::UPnPPlayer::State::paused($client);
	$s->{startAt} = 0;
	return {} if Plugins::UPnPPlayer::State::liveMode($client) eq 'stop';

	$s->{newTrack} = 1;
	$client->execute(['playlist', 'index', '+0']);
	# LMS stops a paused track it cannot seek in: still paused for controllers
	$s->{held} = 1 if $paused && Plugins::UPnPPlayer::State::liveMode($client) eq 'stop';
	return _answerOnceAudible($client, 'Previous');
}

# transport state
sub _getTransportInfo {
	my ($client) = @_;
	Plugins::UPnPPlayer::LmsEvents::syncOnQuery($client);
	return {
		CurrentTransportState  => Plugins::UPnPPlayer::State::transportState($client),
		CurrentTransportStatus => 'OK',
		CurrentSpeed           => '1',
	};
}

# track, duration, metadata and position
sub _getPositionInfo {
	my ($client) = @_;
	Plugins::UPnPPlayer::LmsEvents::syncOnQuery($client);

	my $uri  = Plugins::UPnPPlayer::State::currentUri($client);
	my $meta = Plugins::UPnPPlayer::State::getMeta($uri);
	my $pos  = secondsToHms(Plugins::UPnPPlayer::State::positionNow($client));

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

# current and next track with their metadata
sub _getMediaInfo {
	my ($client) = @_;
	Plugins::UPnPPlayer::LmsEvents::syncOnQuery($client);

	my $s       = \%Plugins::UPnPPlayer::State::S;
	my $uri     = Plugins::UPnPPlayer::State::currentUri($client);
	my $next    = $s->{nextUri};
	my $meta    = Plugins::UPnPPlayer::State::getMeta($uri);
	my $dur     = secondsToHms(Plugins::UPnPPlayer::State::durationFor($client, $uri));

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

# AVTransport variables for events
sub currentStateForEventing {
	my $client = shift;
	my $s   = \%Plugins::UPnPPlayer::State::S;
	my $uri = Plugins::UPnPPlayer::State::currentUri($client);
	my $dur = secondsToHms(Plugins::UPnPPlayer::State::durationFor($client, $uri));
	my $pos = secondsToHms(Plugins::UPnPPlayer::State::positionNow($client));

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
