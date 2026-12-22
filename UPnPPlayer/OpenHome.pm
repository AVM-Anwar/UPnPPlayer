package Plugins::UPnPPlayer::OpenHome;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# OpenHome renderer (Product, Playlist, Info, Time, Volume) for controllers such as BubbleDS: holds the whole playlist
# the controller sends, plays it on SqueezeLite one track at a time with the next one queued in LMS, and keeps it in a file.

use strict;
use warnings;

use File::Spec;
use MIME::Base64 ();
use Time::HiRes ();

use Slim::Utils::Log;
use Slim::Utils::Prefs;

use Plugins::UPnPPlayer::Util qw(xmlEscape xmlUnescape decodeText soapFault toBool);
use Plugins::UPnPPlayer::State;
use Plugins::UPnPPlayer::Didl;
use Plugins::UPnPPlayer::ConnectionManager;
use Plugins::UPnPPlayer::RenderingControl;

my $log         = logger('plugin.upnpplayer');
my $prefs       = preferences('plugin.upnpplayer');
my $serverPrefs = preferences('server');

use constant {
	TRACKS_MAX  => 1000,
	META_KEEP   => 32 * 1024,
	FILE_NAME   => 'UPnPPlayer-OpenHome-Playlist.txt',
	FILE_MAGIC  => 'UPNPPLAYER-OPENHOME-PLAYLIST 1',
};

my $SOURCE_XML = '<SourceList><Source><Name>Playlist</Name><Type>Playlist</Type><Visible>true</Visible></Source></SourceList>';

my %CODEC = (
	flc => 'FLAC', flac => 'FLAC', mp3 => 'MP3', wav => 'WAV', aif => 'AIFF', pcm => 'PCM',
	alc => 'ALAC', aac => 'AAC', mp4 => 'AAC', ogg => 'Ogg Vorbis', ops => 'Opus',
	dsf => 'DSD', dff => 'DSD', wma => 'WMA',
);
my %LOSSY = map { $_ => 1 } ('MP3', 'AAC', 'Ogg Vorbis', 'Opus', 'WMA');

my @LIST;
my (%POS, $posValid);
my $nextId     = 1;
my $currentId  = 0;
my $queuedId   = 0;
my $token      = 1;
my $trackCount = 0;
my ($repeat, $shuffle) = (0, 0);
my $active     = 0;
my $userStop   = 0;
my ($dirty, $loaded, $posted, $lastAuto) = (0, 0, 0, 0);
my $pendingStart = 0;
our %EXPECT;

# runs an LMS command; playlist commands are noted so their events are not taken for outside control
sub _exec {
	my ($client, @cmd) = @_;
	if ($cmd[0] eq 'playlist') {
		my $e = $EXPECT{ $cmd[1] } ||= [0, 0];
		$e->[0] = 0 if time() - $e->[1] > 5;
		$e->[0]++;
		$e->[1] = time();
	}
	local $Plugins::UPnPPlayer::State::BUSY = 1;
	$client->execute([@cmd]);
}

# true if an LMS playlist event came from the plugin's own command
sub _expected {
	my $e = $EXPECT{ $_[0] } or return 0;
	return 0 unless $e->[0] > 0 && time() - $e->[1] <= 5;
	$e->[0]--;
	return 1;
}

# true when OpenHome is switched on
sub enabled { return $prefs->get('openHome') ? 1 : 0 }
# true while the OpenHome playlist drives playback
sub active  { return $active }

# true/false text
sub _b { return $_[0] ? 'true' : 'false' }

# list position of a track id, -1 if not found
sub _index {
	my $id = shift or return -1;
	if (!$posValid) {
		%POS = map { $LIST[$_]{id} => $_ } 0 .. $#LIST;
		$posValid = 1;
	}
	return $POS{$id} // -1;
}

# the list changed: positions rebuilt, token raised
sub _changed { $posValid = 0; $token++ }

# id of the track after this one (shuffle, repeat), 0 if none
sub _nextAfter {
	my $id = shift;
	return 0 unless @LIST;
	my $i = _index($id);
	if ($shuffle && @LIST > 1) {
		my $j;
		do { $j = int(rand(scalar @LIST)) } while ($j == $i);
		return $LIST[$j]{id};
	}
	return $LIST[0]{id} if $i < 0;
	return $LIST[$i + 1]{id} if $i + 1 < @LIST;
	return $repeat ? $LIST[0]{id} : 0;
}

# id of the track before this one (repeat), 0 if none
sub _prevBefore {
	my $i = _index(shift);
	return $LIST[$i - 1]{id} if $i > 0;
	return $LIST[-1]{id} if $i == 0 && $repeat;
	return 0;
}

# playlist entry with its metadata and ReadList row
sub _makeEntry {
	my ($id, $uri, $rawMeta) = @_;

	my $m = decodeText($rawMeta // '');
	if (length($m) > META_KEEP) {
		$m = xmlEscape(Plugins::UPnPPlayer::Didl::build(Plugins::UPnPPlayer::Didl::parse(xmlUnescape($m), $uri)));
	}

	return {
		id      => $id,
		uri     => $uri,
		metaEsc => $m,
		row     => xmlEscape("<Entry><Id>$id</Id><Uri>" . xmlEscape($uri) . "</Uri><Metadata>$m</Metadata></Entry>"),
	};
}

# parsed metadata of an entry (parsed once)
sub _metaOf {
	my $e = shift;
	return $e->{m} ||= Plugins::UPnPPlayer::Didl::parse(xmlUnescape($e->{metaEsc}), $e->{uri});
}

# marks a change; sent as one event once the request or LMS event is handled (flush), no timer
sub _post { $posted = 1 }

# sends a marked change; saves the playlist when not playing
sub flush {
	_doPost() if $posted;
	if ($dirty) {
		my $client = Plugins::UPnPPlayer::State::targetClient();
		_save() unless $client && Plugins::UPnPPlayer::State::liveMode($client) eq 'play';
	}
}

# sends OpenHome events, unless a reply is waiting for the audio
sub _doPost {
	return if Plugins::UPnPPlayer::AVTransport::replyWaiting();
	$posted = 0;
	Plugins::UPnPPlayer::GENA::notifyAll(av => 0, oh => 1);
}

# removes the queued next track from LMS's playlist
sub _dropQueued {
	my ($client, $uri) = @_;
	my $q = Plugins::UPnPPlayer::State::queuedIndex($client, $uri);
	return if $q < 0;
	local $Plugins::UPnPPlayer::State::BUSY = 1;
	$client->execute(['playlist', 'delete', $q]);
}

# adds the next playlist track to LMS's playlist
sub _queueNext {
	my $client = shift;
	return unless $active && $client;
	return if $pendingStart;

	my $s   = \%Plugins::UPnPPlayer::State::S;
	my $old = $s->{nextUri};

	# with shuffle, keep the track already picked
	return if $shuffle && $queuedId && $queuedId != $currentId && _index($queuedId) >= 0;

	my $n = _nextAfter($currentId);
	my $i = _index($n);

	# nothing comes next: remove any queued track
	if ($i < 0) {
		_dropQueued($client, $old);
		$queuedId = 0;
		$s->{nextUri} = '';
		return;
	}
	return if $n == $queuedId && length $old;

	# replace the queued track in LMS with the next one
	my $e = $LIST[$i];
	my $m = _metaOf($e);

	_dropQueued($client, $old);
	Plugins::UPnPPlayer::State::setMeta($e->{uri}, $m);
	$s->{nextUri} = $e->{uri};
	$queuedId = $n;

	$log->info("OpenHome: queued next, playlist track $n (" . ($i + 1) . ' of ' . scalar(@LIST) . "): $e->{uri}");

	_exec($client, 'playlist', 'addtracks', 'listRef', [$e->{uri}]);
}

# LMS's newsong: the track is playing, so the next one is added now (event-driven, no timer)
sub _started {
	return unless $pendingStart;
	$pendingStart = 0;
	_queueNext(Plugins::UPnPPlayer::State::targetClient());
}

# plays a playlist track from the start (with hold: only loads it)
sub _start {
	my ($client, $id, $hold) = @_;
	my $i = _index($id);
	return if $i < 0;

	my $e = $LIST[$i];
	my $m = _metaOf($e);
	Plugins::UPnPPlayer::State::setMeta($e->{uri}, $m);

	# the shared state now follows this track
	my $s = \%Plugins::UPnPPlayer::State::S;
	$s->{owned}          = 1;
	$s->{currentUri}     = $e->{uri};
	$s->{nextUri}        = '';
	$s->{numberOfTracks} = scalar @LIST;
	$s->{currentTrack}   = $i + 1;
	$s->{seeking}        = 0;
	$s->{newTrack}       = 1;
	$s->{held}           = $hold && Plugins::UPnPPlayer::State::paused($client) ? 1 : 0;
	$s->{startAt}        = 0;

	# OpenHome's own state
	$currentId = $id;
	$queuedId  = 0;
	$active    = 1;
	$userStop  = 0;
	$trackCount++;

	$log->info('OpenHome: ' . ($hold ? $s->{held} ? 'paused on' : 'stopped on' : 'playing') . " playlist track $id: $e->{uri} (title=$m->{title})");

	# clear LMS's playlist and play the track; the next one is queued once it plays
	$pendingStart = 1;

	_exec($client, 'playlist', 'clear');
	_exec($client, 'playlist', $hold ? 'add' : 'play', $e->{uri}, $m->{title});
	_markDirty();
}

# moves LMS on to the track already queued
sub _skipToQueued {
	my ($client, $id) = @_;
	return 0 unless $active && $id && $id == $queuedId && $id != $currentId;
	return 0 unless Plugins::UPnPPlayer::AVTransport::skipToQueued($client);

	my $paused = Plugins::UPnPPlayer::State::liveMode($client) eq 'pause';
	$Plugins::UPnPPlayer::State::S{newTrack} = 1;
	$log->info("OpenHome: playing playlist track $id (already queued in LMS)");
	_advanced($client);
	$client->execute(['play']) if $paused;
	return 1;
}

# moves to the next playlist track (with hold: only loads it); false if there is none
sub nextTrack {
	my ($client, $hold) = @_;
	my $n = _nextAfter($currentId);
	if ($n && $hold) { _start($client, $n, 1) }
	elsif ($n) { _skipToQueued($client, $n) or _start($client, $n) }
	_post();
	return $n;
}

# plays the current track again from the start
sub _restartCurrent {
	my $client = shift;
	return 0 unless $active && Plugins::UPnPPlayer::State::liveMode($client) ne 'stop';
	my $paused = Plugins::UPnPPlayer::State::liveMode($client) eq 'pause';
	$Plugins::UPnPPlayer::State::S{newTrack} = 1;
	$client->execute(['playlist', 'index', '+0']);
	$client->execute(['play']) if $paused;
	return 1;
}

# follows LMS on to the next track and queues the one after
sub _advanced {
	my $client = shift;

	# find the track LMS moved on to: the queued one, else the next one with the same address
	my $i = _index($queuedId);
	if ($i < 0) {
		my $uri = $Plugins::UPnPPlayer::State::S{currentUri};
		my $c = _index($currentId);
		for my $k (1 .. scalar @LIST) {
			my $j = (($c < 0 ? 0 : $c) + $k) % @LIST;
			if ($LIST[$j]{uri} eq $uri) { $i = $j; last }
		}
	}

	$queuedId = 0;
	# not in the playlist: OpenHome lets go; else it becomes current and the next one is queued
	if ($i < 0) {
		$log->info('OpenHome: LMS moved on to a track that is not in the playlist');
		$active = 0;
		$currentId = 0;
	}
	else {
		$currentId = $LIST[$i]{id};
		$trackCount++;
		my $s = \%Plugins::UPnPPlayer::State::S;
		$s->{currentTrack}   = $i + 1;
		$s->{numberOfTracks} = scalar @LIST;
		$log->info("OpenHome: now on playlist track $currentId (" . ($i + 1) . ' of ' . scalar(@LIST) . ')');
		_queueNext($client);
	}
	_markDirty();
	_post();
}

# LMS has moved on to the queued track
sub onAdvance {
	my $client = shift;
	return unless $active;
	_advanced($client);
}

# playback was started outside the playlist: OpenHome lets go
sub _foreign {
	return unless $active;
	$log->info('OpenHome: playback was taken over outside the playlist');
	$active       = 0;
	$queuedId     = 0;
	$pendingStart = 0;
	_post();
}

# a UPnP AV track was loaded: OpenHome lets go
sub onAvTransportUri {
	return unless $active;
	$pendingStart = 0;
	$active    = 0;
	$queuedId  = 0;
	$currentId = 0;
	_post();
}

# marks a stop by the user
sub onUserStop { $userStop = 1 }

# acts on an LMS event: track start, outside control, end of track
sub onLmsEvent {
	my ($client, $event, $sub, $mode) = @_;
	return unless $loaded;

	$userStop = 1 if $event eq 'stop' && $mode eq 'stop';

	# a track started; a playlist change not made by the plugin takes over
	if ($event eq 'playlist') {
		if ($sub eq 'newsong') {
			_started();
		}
		elsif ($sub =~ /^(?:play|add|clear|load|insert|resume|(?:play|load|add|insert)(?:tracks|album))$/) {
			_foreign() unless _expected($sub);
		}
	}

	# LMS's stop comes after a jump has already restarted, so only a real end finds mode stop
	_endCheck() if $active && !$userStop && !$pendingStart && $event eq 'playlist' && $sub eq 'stop';

	_save() if $dirty && $mode ne 'play';
}

# at the end of a track: starts the next one, or stops at the end of the list
sub _endCheck {
	return unless $active && !$userStop && !$pendingStart;
	my $client = Plugins::UPnPPlayer::State::targetClient() or return;
	return unless Plugins::UPnPPlayer::State::liveMode($client) eq 'stop';
	return if $Plugins::UPnPPlayer::State::S{held};

	my $now = Time::HiRes::time();
	my $n   = _nextAfter($currentId);

	# end of the list, tracks ending as soon as they start, or start the next track
	if (!$n || $n == $currentId) {
		$log->info('OpenHome: end of playlist');
		$userStop = 1;
	}
	elsif ($now - $lastAuto < 2) {
		$log->warn('OpenHome: tracks are ending as soon as they start -- stopping here');
		$userStop = 1;
	}
	else {
		$log->info("OpenHome: track ended with nothing queued -- starting playlist track $n");
		$lastAuto = $now;
		_start($client, $n);
	}
	_post();
}


# Playing, Paused, Stopped or Buffering
sub _transportState {
	my $client = shift or return 'Stopped';
	my $mode = Plugins::UPnPPlayer::State::liveMode($client);
	return 'Paused' if Plugins::UPnPPlayer::State::paused($client);
	return 'Stopped' if $mode ne 'play';
	return Plugins::UPnPPlayer::State::transportState($client) eq 'TRANSITIONING' ? 'Buffering' : 'Playing';
}

# playlist ids, base64
sub _idArray {
	return MIME::Base64::encode_base64(pack('N*', map { $_->{id} } @LIST), '');
}

# address of the renderer icon
sub _imageUri {
	my $ip   = Plugins::UPnPPlayer::HTTPServer::ip() || '';
	my $port = Plugins::UPnPPlayer::HTTPServer::httpPort() || '';
	return length $ip ? "http://$ip:$port/upnpplayer/images/AA-icon-335.png" : '';
}

# address and metadata of the current track
sub _currentTrack {
	my $client = shift;
	my $i = _index($currentId);
	return ($LIST[$i]{uri}, \$LIST[$i]{metaEsc}) if $active && $i >= 0;

	my $uri = $client ? Plugins::UPnPPlayer::State::currentUri($client) : '';
	return ($uri, length $uri ? Plugins::UPnPPlayer::Didl::build(Plugins::UPnPPlayer::State::getMeta($uri)) : '');
}

# sample rate, bit depth, bit rate and codec of the playing track
sub _details {
	my $client = shift;
	my ($rate, $bits, $codec) = (0, 0, '');

	if ($client && Plugins::UPnPPlayer::State::liveMode($client) ne 'stop') {
		my $song = eval { $client->playingSong };
		if ($song) {
			# LMS sets rate and size on the song only for local files; for a stream they are on the track
			my $track = eval { $song->currentTrack };
			$rate  = eval { $song->samplerate } || ($track && eval { $track->samplerate }) || 0;
			$bits  = eval { $song->samplesize } || ($track && eval { $track->samplesize }) || 0;
			$codec = $CODEC{ lc(eval { $song->streamformat } || '') } || '';
		}
	}
	$_ = ($_ =~ /^(\d+)/ ? $1 : 0) for $rate, $bits;
	return ($rate, $bits, $rate * $bits * 2, $codec);
}

# state variables of an OpenHome service
sub stateForEventing {
	my ($service, $client) = @_;

	# Playlist: state, repeat, shuffle, current id and the id list
	if ($service eq 'Playlist') {
		return [
			TransportState => _transportState($client),
			Repeat         => _b($repeat),
			Shuffle        => _b($shuffle),
			Id             => $currentId,
			IdArray        => _idArray(),
			TracksMax      => TRACKS_MAX,
			ProtocolInfo   => Plugins::UPnPPlayer::ConnectionManager::sinkProtocolInfo(),
		];
	}
	# Info: current track, its metadata and audio details
	if ($service eq 'Info') {
		my ($uri, $meta) = _currentTrack($client);
		my ($rate, $bits, $bps, $codec) = _details($client);
		return [
			TrackCount    => $trackCount,
			DetailsCount  => $trackCount,
			MetatextCount => 0,
			Uri           => $uri,
			Metadata      => $meta,
			Duration      => ($client && length $uri ? int(Plugins::UPnPPlayer::State::durationFor($client, $uri) + 0.5) : 0),
			BitRate       => $bps,
			BitDepth      => $bits,
			SampleRate    => $rate,
			Lossless      => _b(length $codec && !$LOSSY{$codec}),
			CodecName     => $codec,
			Metatext      => '',
		];
	}
	# Time: duration and position (0 until a new track is heard)
	if ($service eq 'Time') {
		my $uri = $client ? Plugins::UPnPPlayer::State::currentUri($client) : '';
		return [
			TrackCount => $trackCount,
			Duration   => ($client && length $uri ? int(Plugins::UPnPPlayer::State::durationFor($client, $uri) + 0.5) : 0),
			Seconds    => ($client ? int(Plugins::UPnPPlayer::State::positionNow($client)) : 0),
		];
	}
	# Volume: LMS volume and mute; balance and fade not supported
	if ($service eq 'Volume') {
		return [
			Volume      => ($client ? Plugins::UPnPPlayer::RenderingControl::_volume($client) : 0),
			Mute        => _b($client && Plugins::UPnPPlayer::RenderingControl::_muted($client)),
			Balance     => 0, Fade => 0,
			VolumeLimit => 100, VolumeMax => 100, VolumeUnity => 100,
			VolumeSteps => 100, VolumeMilliDbPerStep => 500,
			BalanceMax  => 0, FadeMax => 0,
		];
	}
	# Product: names, icon and the one source, Playlist
	if ($service eq 'Product') {
		my $img = _imageUri();
		return [
			ManufacturerName => 'AA Audio', ManufacturerInfo => '', ManufacturerUrl => '', ManufacturerImageUri => $img,
			ModelName   => 'UPnPPlayer', ModelInfo => 'LMS UPnP Endpoint to SqueezeLite', ModelUrl => '', ModelImageUri => $img,
			ProductRoom => ($prefs->get('friendlyName') || 'LMS UPnP Player'),
			ProductName => 'UPnPPlayer', ProductInfo => '', ProductUrl => '', ProductImageUri => $img,
			Standby     => 'false',
			SourceIndex => 0, SourceCount => 1, SourceXml => $SOURCE_XML,
			Attributes  => 'Info Time Volume',
		];
	}
	return [];
}

# answers OpenHome actions
sub handle {
	my ($service, $action, $args) = @_;

	soapFault(401, 'Invalid Action') unless enabled();

	my $client = Plugins::UPnPPlayer::State::targetClient();

	# Product works without a player; the other services need the target player
	return _product($client, $action, $args)  if $service eq 'Product';

	soapFault(501, 'Action Failed') unless $client;

	return _playlist($client, $action, $args) if $service eq 'Playlist';
	return _info($client, $action)            if $service eq 'Info';
	return _volume($client, $action, $args)   if $service eq 'Volume';
	if ($service eq 'Time' && $action eq 'Time') {
		return { @{ stateForEventing('Time', $client) } };
	}
	soapFault(401, 'Invalid Action');
}

# whole number from text, undef if not one
sub _uint {
	my $v = shift;
	return defined $v && $v =~ /^\s*(\d+)\s*$/ ? $1 + 0 : undef;
}

# Playlist actions
sub _playlist {
	my ($client, $a, $args) = @_;

	my $mode = Plugins::UPnPPlayer::State::liveMode($client);

	# Play: resume from pause, else start the current (or first) track
	if ($a eq 'Play') {
		if ($active) {
			if (Plugins::UPnPPlayer::State::paused($client)) { $userStop = 0; Plugins::UPnPPlayer::AVTransport::resume($client); _post(); return {} }
			return {} if $mode ne 'stop';
		}
		my $id = _index($currentId) >= 0 ? $currentId : _nextAfter(0);
		soapFault(801, 'Playlist is empty') unless $id;
		_start($client, $id);
		_post();
		return {};
	}
	# Pause and Stop
	if ($a eq 'Pause') { $client->execute(['pause', 1]); return {} }
	if ($a eq 'Stop')  { $userStop = 1; Plugins::UPnPPlayer::State::endHold(); $client->execute(['stop']); return {} }
	# Next: move to the queued track if it is the next one, else start it
	if ($a eq 'Next') { nextTrack($client); return {} }
	# Previous: the track before, else restart the current one
	if ($a eq 'Previous') {
		my $p = _prevBefore($currentId);
		if ($p) { _start($client, $p) }
		elsif (_index($currentId) >= 0) { _restartCurrent($client) or _start($client, $currentId) }
		_post();
		return {};
	}
	# repeat and shuffle; the next track is picked again
	if ($a eq 'SetRepeat' || $a eq 'SetShuffle') {
		if ($a eq 'SetRepeat') { $repeat = toBool($args->{Value}) }
		else { $shuffle = toBool($args->{Value}); $queuedId = 0 if $queuedId && !$shuffle }
		_queueNext($client);
		_markDirty();
		_post();
		return {};
	}
	# repeat and shuffle state
	return { Value => _b($repeat) }  if $a eq 'Repeat';
	return { Value => _b($shuffle) } if $a eq 'Shuffle';
	# seek to a time (relative: from the current position)
	if ($a eq 'SeekSecondAbsolute' || $a eq 'SeekSecondRelative') {
		my ($v) = ($args->{Value} // '') =~ /^\s*(-?\d+)\s*$/ or soapFault(402, 'Invalid Args');
		$v += int(Plugins::UPnPPlayer::State::positionNow($client)) if $a eq 'SeekSecondRelative';
		$v = 0 if $v < 0;
		# paused on a loaded track: Play starts there
		if ($mode eq 'stop' && $Plugins::UPnPPlayer::State::S{held}) { $Plugins::UPnPPlayer::State::S{startAt} = $v; _post(); return {} }
		soapFault(801, 'Seek failed') if $mode eq 'stop';
		Plugins::UPnPPlayer::LmsEvents::beginSeek() if $mode eq 'play';
		$client->execute(['time', $v]);
		_post();
		return {};
	}
	# play a given track: restart it, move to the queued one, or start it
	if ($a eq 'SeekId' || $a eq 'SeekIndex') {
		my $v = _uint($args->{Value});
		my $id;
		if ($a eq 'SeekId') {
			soapFault(800, 'Id not found') unless defined $v && _index($v) >= 0;
			$id = $v;
		}
		else {
			soapFault(802, 'Index out of range') unless defined $v && $v < @LIST;
			$id = $LIST[$v]{id};
		}
		($id == $currentId && _restartCurrent($client)) or _skipToQueued($client, $id) or _start($client, $id);
		_post();
		return {};
	}
	# transport state and current id
	return { Value => _transportState($client) } if $a eq 'TransportState';
	return { Value => $currentId }               if $a eq 'Id';
	# one track's address and metadata
	if ($a eq 'Read') {
		my $i = _index(_uint($args->{Id}));
		soapFault(800, 'Id not found') if $i < 0;
		return { Uri => $LIST[$i]{uri}, Metadata => \$LIST[$i]{metaEsc} };
	}
	# several tracks as a TrackList
	if ($a eq 'ReadList') {
		my $out = '&lt;TrackList&gt;';
		for my $tok (split ' ', ($args->{IdList} // '')) {
			my $i = _index(_uint($tok));
			$out .= $LIST[$i]{row} if $i >= 0;
		}
		$out .= '&lt;/TrackList&gt;';
		return { TrackList => \$out };
	}
	# add a track after a given id (0 = at the start); the next track is queued again
	if ($a eq 'Insert') {
		my $after = _uint($args->{AfterId}) || 0;
		my $pos = 0;
		if ($after) {
			my $i = _index($after);
			soapFault(800, 'Id not found') if $i < 0;
			$pos = $i + 1;
		}
		soapFault(801, 'Playlist full') if @LIST >= TRACKS_MAX;
		my $uri = $args->{Uri};
		soapFault(402, 'Invalid Args') unless defined $uri && length $uri;

		my $e = _makeEntry($nextId++, $uri, $args->{Metadata});
		splice(@LIST, $pos, 0, $e);
		_changed();
		_queueNext($client);
		_markDirty();
		_post();
		return { NewId => $e->{id} };
	}
	# remove a track; if it was playing, the next one starts (or OpenHome playback stops)
	if ($a eq 'DeleteId') {
		my $id = _uint($args->{Value});
		my $i  = _index($id);
		soapFault(800, 'Id not found') if $i < 0;

		my $wasCurrent = $id == $currentId && $active;
		my $follow = $wasCurrent ? _nextAfter($id) : 0;
		$follow = 0 if $follow == $id;

		splice(@LIST, $i, 1);
		_changed();
		$queuedId = 0 if $id == $queuedId;

		if ($wasCurrent) {
			if ($follow && $mode ne 'stop') { _start($client, $follow) }
			else { _deactivate($client) }
		}
		elsif ($id == $currentId) { $currentId = 0 }
		else { _queueNext($client) }

		_markDirty();
		_post();
		return {};
	}
	# empty the playlist and stop OpenHome playback
	if ($a eq 'DeleteAll') {
		@LIST = ();
		_changed();
		if ($active) { _deactivate($client) }
		else { $currentId = $queuedId = 0 }
		_markDirty();
		_post();
		return {};
	}
	# size limit, id list and its change token, accepted formats
	return { Value => TRACKS_MAX } if $a eq 'TracksMax';
	return { Token => $token, Array => _idArray() } if $a eq 'IdArray';
	if ($a eq 'IdArrayChanged') {
		my $t = _uint($args->{Token});
		return { Value => _b(!defined $t || $t != $token) };
	}
	return { Value => Plugins::UPnPPlayer::ConnectionManager::sinkProtocolInfo() } if $a eq 'ProtocolInfo';

	soapFault(401, 'Invalid Action');
}

# stops OpenHome playback and clears LMS's playlist
sub _deactivate {
	my $client = shift;
	$active = 0;
	$userStop = 1;
	$currentId = $queuedId = 0;
	Plugins::UPnPPlayer::State::resetState();
	local $Plugins::UPnPPlayer::State::BUSY = 1;
	$client->execute(['playlist', 'clear']);
}

# picks named values from a state list
sub _pick {
	my ($state, @map) = @_;
	my %s = @$state;
	my %r;
	while (my ($out, $in) = splice(@map, 0, 2)) { $r{$out} = $s{$in} // '' }
	return \%r;
}

# Product actions
sub _product {
	my ($client, $a, $args) = @_;
	my $s = stateForEventing('Product', $client);

	# manufacturer, model and product details
	return _pick($s, Name => 'ManufacturerName', Info => 'ManufacturerInfo', Url => 'ManufacturerUrl', ImageUri => 'ManufacturerImageUri') if $a eq 'Manufacturer';
	return _pick($s, Name => 'ModelName', Info => 'ModelInfo', Url => 'ModelUrl', ImageUri => 'ModelImageUri') if $a eq 'Model';
	return _pick($s, Room => 'ProductRoom', Name => 'ProductName', Info => 'ProductInfo', Url => 'ProductUrl', ImageUri => 'ProductImageUri') if $a eq 'Product';
	# standby is never on; the only source is Playlist
	return { Value => 'false' }     if $a eq 'Standby';
	return {}                       if $a eq 'SetStandby';
	return { Value => 1 }           if $a eq 'SourceCount';
	return { Value => $SOURCE_XML } if $a eq 'SourceXml';
	return { Value => 0 }           if $a eq 'SourceIndex';
	if ($a eq 'SetSourceIndex') {
		soapFault(800, 'Source index out of range') unless (_uint($args->{Value}) // 1) == 0;
		return {};
	}
	if ($a eq 'SetSourceIndexByName') {
		soapFault(800, 'Source not found') unless ($args->{Value} // '') eq 'Playlist';
		return {};
	}
	if ($a eq 'Source') {
		soapFault(800, 'Source index out of range') unless (_uint($args->{Index}) // 1) == 0;
		return { SystemName => 'Playlist', Type => 'Playlist', Name => 'Playlist', Visible => 'true' };
	}
	return { Value => 'Info Time Volume' } if $a eq 'Attributes';
	return { Value => 0 }                  if $a eq 'SourceXmlChangeCount';

	soapFault(401, 'Invalid Action');
}

# Info actions
sub _info {
	my ($client, $a) = @_;
	my $s = stateForEventing('Info', $client);

	return _pick($s, TrackCount => 'TrackCount', DetailsCount => 'DetailsCount', MetatextCount => 'MetatextCount') if $a eq 'Counters';
	return _pick($s, Uri => 'Uri', Metadata => 'Metadata') if $a eq 'Track';
	return _pick($s, map { $_ => $_ } qw(Duration BitRate BitDepth SampleRate Lossless CodecName)) if $a eq 'Details';
	return { Value => '' } if $a eq 'Metatext';

	soapFault(401, 'Invalid Action');
}

# Volume actions
sub _volume {
	my ($client, $a, $args) = @_;

	my $vol = Plugins::UPnPPlayer::RenderingControl::_volume($client);
	# sets the LMS volume (0-100), noting that OpenHome made the change
	my $set = sub {
		my $v = shift;
		$v = 0 if $v < 0;
		$v = 100 if $v > 100;
		$Plugins::UPnPPlayer::LmsEvents::VOLUME_FROM = 'oh';
		$client->execute(['mixer', 'volume', $v]);
		return {};
	};

	# fixed characteristics
	return { VolumeMax => 100, VolumeUnity => 100, VolumeSteps => 100, VolumeMilliDbPerStep => 500, BalanceMax => 0, FadeMax => 0 }
		if $a eq 'Characteristics';
	# volume set, up, down and read
	if ($a eq 'SetVolume') {
		my $v = _uint($args->{Value});
		soapFault(402, 'Invalid Args') unless defined $v;
		return $set->($v);
	}
	return $set->($vol + 1) if $a eq 'VolumeInc';
	return $set->($vol - 1) if $a eq 'VolumeDec';
	return { Value => $vol } if $a eq 'Volume';
	# mute set and read
	if ($a eq 'SetMute') {
		$Plugins::UPnPPlayer::LmsEvents::VOLUME_FROM = 'oh';
		$client->execute(['mixer', 'muting', toBool($args->{Value})]);
		return {};
	}
	return { Value => _b(Plugins::UPnPPlayer::RenderingControl::_muted($client)) } if $a eq 'Mute';
	# limit, balance and fade: fixed; changes are accepted and ignored
	return { Value => 100 } if $a eq 'VolumeLimit';
	return { Value => 0 }   if $a eq 'Balance' || $a eq 'Fade';
	return {} if $a =~ /^(?:SetBalance|SetFade|BalanceInc|BalanceDec|FadeInc|FadeDec)$/;

	soapFault(401, 'Invalid Action');
}

# playlist file in LMS's cache folder
sub _path {
	my $dir = $serverPrefs->get('cachedir') or return undef;
	return File::Spec->catfile($dir, FILE_NAME);
}

# escapes backslash, newline, CR and tab for the playlist file
sub _enc {
	my $s = shift;
	return $s unless $s =~ tr/\\\n\r\t//;
	$s =~ s/\\/\\\\/g;
	$s =~ s/\n/\\n/g;
	$s =~ s/\r/\\r/g;
	$s =~ s/\t/\\t/g;
	return $s;
}

my %DEC = (n => "\n", r => "\r", t => "\t", '\\' => '\\');
# undoes _enc
sub _dec {
	my $s = shift;
	$s =~ s/\\(.)/exists $DEC{$1} ? $DEC{$1} : $1/ge if index($s, '\\') >= 0;
	return $s;
}

# saved by flush (when not playing) and by stop; no timer
sub _markDirty { $dirty = 1 }

# writes the playlist file
sub _save {
	return unless $dirty;
	$dirty = 0;
	my $path = _path() or return;

	# header line (version, next id, current id, repeat, shuffle), then one line per track
	my $data = join("\n",
		join("\t", FILE_MAGIC, $nextId, $currentId, $repeat ? 1 : 0, $shuffle ? 1 : 0),
		map { join("\t", $_->{id}, _enc($_->{uri}), _enc($_->{metaEsc})) } @LIST
	) . "\n";
	utf8::encode($data);

	# written to a temporary file, then renamed over the old one
	my $tmp = "$path.tmp";
	if (open(my $fh, '>:raw', $tmp)) {
		my $ok = print $fh $data;
		$ok = close($fh) && $ok;
		if ($ok && rename($tmp, $path)) {
			main::DEBUGLOG && $log->is_debug && $log->debug('OpenHome: playlist saved (' . scalar(@LIST) . ' tracks)');
			return;
		}
	}
	$log->warn("OpenHome: could not save the playlist to $path: $!");
}

# reads the playlist file
sub _load {
	my $path = _path() or return;
	open(my $fh, '<:raw', $path) or return;
	my $data = do { local $/; <$fh> };
	close $fh;
	return unless defined $data && utf8::decode($data);

	# check the header line
	my ($head, @rows) = split /\n/, $data;
	my ($magic, $nid, $cur, $rep, $shuf) = split /\t/, ($head // '');
	return unless defined $magic && $magic eq FILE_MAGIC;

	# read the tracks (1000 at most)
	@LIST = ();
	my $max = 0;
	for my $row (@rows) {
		my ($id, $uri, $meta) = split /\t/, $row, 3;
		next unless defined $uri && $id =~ /^\d+$/ && $id > 0 && length $uri;
		last if @LIST >= TRACKS_MAX;
		push @LIST, _makeEntry($id + 0, _dec($uri), _dec($meta // ''));
		$max = $id if $id > $max;
	}
	$posValid = 0;

	# restore the next id, repeat, shuffle, and the current track if it is still listed
	$nextId    = ($nid && $nid =~ /^\d+$/ && $nid > $max) ? $nid + 0 : $max + 1;
	$repeat    = $rep ? 1 : 0;
	$shuffle   = $shuf ? 1 : 0;
	$currentId = ($cur && $cur =~ /^\d+$/ && _index($cur + 0) >= 0) ? $cur + 0 : 0;

	$log->info('OpenHome: playlist loaded, ' . scalar(@LIST) . " track(s) from $path");
}

# loads the saved playlist, once
sub start {
	return unless enabled();
	if (!$loaded++) {
		_load();
	}
	$log->info('OpenHome on: Product, Playlist, Info, Time, Volume');
}

# saves the playlist and lets go
sub stop {
	$posted = 0;
	$pendingStart = 0;
	%EXPECT = ();
	_save();
	$active   = 0;
	$queuedId = 0;
}

1;
