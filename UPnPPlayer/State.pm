package Plugins::UPnPPlayer::State;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# Shared state: which player is driven, the current and next track, and the metadata of recent tracks.
# Reads LMS's live play mode, position and duration, and turns them into the UPnP transport state.

use strict;
use warnings;

use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Network;
use Slim::Player::Client;
use Slim::Player::Source;
use Slim::Player::Playlist;
use Slim::Music::Info;
use Scalar::Util qw(blessed);

my $log  = logger('plugin.upnpplayer');
my $prefs = preferences('plugin.upnpplayer');

our %S;

our $BUSY = 0;

# clears the UPnP playback state
sub resetState {
	%S = (
		owned          => 0,
		currentUri     => '',
		nextUri        => '',
		numberOfTracks => 1,
		currentTrack   => 1,
		seeking        => 0,
		starting       => 0,
		held           => 0,
		startAt        => 0,
		index          => undef,
	);
}

# LMS playlist index of the playing song
sub liveIndex {
	my $client = shift;
	return (eval { Slim::Player::Source::playingSongIndex($client) } || 0);
}
resetState();

my $targetMac = '';
my $targetId  = '';

# true for a player on 127.x or ::1
sub _isLoopback {
	my $client = shift or return 0;
	return (($client->ip || '') =~ /^(?:127\.|::1)/) ? 1 : 0;
}


# true for a player on this machine
sub isLocalPlayer {
	my $client = shift or return 0;
	return 1 if _isLoopback($client);

	my $ip = $client->ip || '';
	$ip =~ s/:\d+$//;
	return 0 unless length $ip;

	for my $own (eval { Slim::Utils::Network::serverAddr() }, eval { Slim::Utils::Network::hostAddr() }) {
		return 1 if defined $own && $own eq $ip && $own ne '0.0.0.0';
	}
	return 0;
}

# player's MAC address in lower case
sub _mac {
	my $c = shift or return '';
	return lc($c->macaddress || $c->id || '');
}

# player to drive: the one set in settings, else the one on this machine, else the only one
sub _pick {
	my $want = lc($prefs->get('targetPlayer') || 'auto');
	my @clients = Slim::Player::Client::clients();

	# a player chosen in settings: only that one
	if ($want ne 'auto') {
		for my $c (@clients) { return $c if _mac($c) eq $want }
		return undef;
	}

	# automatic: the player on this machine, else the only one connected
	for my $c (sort { _mac($a) cmp _mac($b) } @clients) { return $c if isLocalPlayer($c) }
	return $clients[0] if @clients == 1;
	return undef;
}

# picks the target player and remembers it
sub resolveTarget {
	my $c = _pick() or return undef;
	my $mac = _mac($c) or return undef;
	$targetMac = $mac;
	$targetId  = $c->id || $mac;
	return $c;
}

# MAC address of the target player
sub targetMac { return $targetMac }

# target player, if it is connected
sub targetClient {
	return undef unless $targetMac;
	my $c = Slim::Player::Client::getClient($targetId);
	return $c if $c && _mac($c) eq $targetMac;
	return undef;
}

# true if this is the target player
sub isTarget {
	my $client = shift or return 0;
	return $targetMac && _mac($client) eq $targetMac ? 1 : 0;
}

# LMS play mode: play, pause or stop
sub liveMode {
	my $client = shift;
	return (eval { Slim::Player::Source::playmode($client) } || 'stop');
}

# address of a playlist track (the playing one by default), after any redirect
sub liveUrl {
	my ($client, $index) = @_;
	my $t = eval { Slim::Player::Playlist::track($client, $index) };
	return '' unless defined $t;
	return $t unless blessed $t;
	my $r = eval { $t->can('redir') && $t->redir };
	return (defined $r && length $r) ? $r : ($t->url // '');
}

# playing position in seconds, from LMS
sub livePosition {
	my $client = shift;
	return (eval { Slim::Player::Source::songTime($client) } || 0);
}

# duration of the playing song, from LMS
sub liveDuration {
	my $client = shift;
	return (eval { Slim::Player::Source::playingSongDuration($client) } || 0);
}

# LMS play mode to UPnP AV transport state
sub transportStateFor {
	my $mode = shift || 'stop';
	return $mode eq 'play' ? 'PLAYING' : $mode eq 'pause' ? 'PAUSED_PLAYBACK' : 'STOPPED';
}

# true once the player is really playing audio
sub audible {
	my $client = shift or return 0;
	return (eval { $client->controller->isPlaying(1) } ? 1 : 0);
}

# true while paused, or while LMS is stopped on a track loaded during a pause
sub paused {
	my $client = shift;
	my $mode = liveMode($client);
	return $mode eq 'pause' || ($mode eq 'stop' && $S{held}) ? 1 : 0;
}

# a stop: the paused state and the start position end
sub endHold { @S{qw(held startAt)} = (0, 0) }

# UPnP AV transport state: TRANSITIONING while seeking or before the audio starts
sub transportState {
	my $client = shift;
	return 'TRANSITIONING' if $S{seeking};
	my $mode = liveMode($client);
	return 'TRANSITIONING' if $mode eq 'play' && !audible($client);
	return 'PAUSED_PLAYBACK' if paused($client);
	return transportStateFor($mode);
}

# a new track is shown at once; its position stays 0 until it is heard
sub startingUp {
	my $client = shift or return 0;
	return $S{newTrack} && !$S{seeking} && transportState($client) eq 'TRANSITIONING' ? 1 : 0;
}

# position to report: where Play starts while stopped or not heard yet, else the live position
sub positionNow {
	my $client = shift;
	return $S{startAt} || 0 if liveMode($client) eq 'stop' || startingUp($client);
	return livePosition($client);
}

# current track's address, from the plugin's state or LMS
sub currentUri {
	my $client = shift;
	return $S{currentUri} if length $S{currentUri};
	return liveUrl($client);
}

# track duration from its metadata, else from LMS
sub durationFor {
	my ($client, $uri) = @_;
	my $m = getMeta($uri);
	return $m->{duration} if $m && defined $m->{duration};
	return liveDuration($client);
}

my (%META, @META_ORDER);
use constant META_MAX => 64;

# stores a track's metadata (last 64 kept; current and next never dropped)
sub setMeta {
	my ($uri, $meta) = @_;
	return unless defined $uri && length $uri;

	push @META_ORDER, $uri unless exists $META{$uri};
	$META{$uri} = $meta;
	_tellDuration($uri, $meta);

	my $guard = @META_ORDER;
	# over 64 entries: drop the oldest, keeping the current and next track's
	while (@META_ORDER > META_MAX && $guard-- > 0) {
		my $old = shift @META_ORDER;
		if ($old eq $S{currentUri} || $old eq $S{nextUri}) {
			push @META_ORDER, $old;
			next;
		}
		delete $META{$old};
	}
}

# gives LMS the duration of an http(s) track, once
sub _tellDuration {
	my ($uri, $meta) = @_;
	my $secs = $meta && $meta->{duration} or return;
	return unless $secs > 0 && $uri =~ m{^https?://}i;
	return if $meta->{_durTold}{$uri}++;

	eval { Slim::Music::Info::setDuration($uri, $secs) };
	$log->warn("could not give LMS the duration of $uri: $@") if $@;
}

# stored metadata for an address
sub getMeta {
	my $uri = shift;
	return undef unless defined $uri && length $uri;
	return $META{$uri};
}

# stores metadata under a track's new address
sub rekeyMeta {
	my ($old, $new) = @_;
	return unless defined $old && defined $new && length $old && length $new;
	return if $old eq $new;
	my $m = $META{$old} or return;
	setMeta($new, $m);
}

# LMS playlist index of the queued next track, -1 if not queued right after the current one
sub queuedIndex {
	my ($client, $uri) = @_;
	return -1 unless defined $uri && length $uri;
	my $n = eval { Slim::Player::Playlist::count($client) } || 0;
	my $i = liveIndex($client);
	return -1 unless $n == $i + 2;
	return (liveUrl($client, $i + 1) eq $uri) ? $i + 1 : -1;
}

# true if the given next track is queued in LMS
sub queuedIsOurs { return queuedIndex(@_) >= 0 ? 1 : 0 }

# clears LMS's playlist when UPnP control ends, if the setting asks
sub releaseIfOwned {
	my ($reason) = @_;
	$reason ||= '';
	return unless $S{owned};

	return unless $prefs->get('clearPlaylistOnDisconnect');

	my $client = targetClient();
	resetState();

	# clear the target player's LMS playlist, or log that it is not connected
	if ($client) {
		$log->info("UPnP control released ($reason): clearing playlist for " . _mac($client));
		local $BUSY = 1;
		$client->execute(['playlist', 'clear']);
	}
	else {
		$log->warn("UPnP control released ($reason): target player not connected, nothing to clear");
	}
}

1;
