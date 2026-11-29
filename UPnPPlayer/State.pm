package Plugins::UPnPPlayer::State;
# © 2026 The Optimization Expert PLT, registration no. 201704000244 (LLP0010370-LGN), trading as AA Audio.
# All rights reserved. Free for personal, non-commercial use.
# Target player, UPnP state, metadata cache, live reads of LMS state.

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

sub resetState {
	%S = (
		owned          => 0,
		currentUri     => '',
		nextUri        => '',
		numberOfTracks => 1,
		currentTrack   => 1,
		seeking        => 0,
		starting       => 0,
	);
}

sub liveIndex {
	my $client = shift;
	return (eval { Slim::Player::Source::playingSongIndex($client) } || 0);
}
resetState();

my $targetMac = '';
my $targetId  = '';

sub _isLoopback {
	my $client = shift or return 0;
	return (($client->ip || '') =~ /^(?:127\.|::1)/) ? 1 : 0;
}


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

sub _mac {
	my $c = shift or return '';
	return lc($c->macaddress || $c->id || '');
}

sub _pick {
	my $want = lc($prefs->get('targetPlayer') || 'auto');
	my @clients = Slim::Player::Client::clients();

	if ($want ne 'auto') {
		for my $c (@clients) { return $c if _mac($c) eq $want }
		return undef;
	}

	for my $c (sort { _mac($a) cmp _mac($b) } @clients) { return $c if isLocalPlayer($c) }
	return $clients[0] if @clients == 1;
	return undef;
}

sub resolveTarget {
	my $c = _pick() or return undef;
	my $mac = _mac($c) or return undef;
	$targetMac = $mac;
	$targetId  = $c->id || $mac;
	return $c;
}

sub targetMac { return $targetMac }

sub targetClient {
	return undef unless $targetMac;
	my $c = Slim::Player::Client::getClient($targetId);
	return $c if $c && _mac($c) eq $targetMac;
	return undef;
}

sub isTarget {
	my $client = shift or return 0;
	return $targetMac && _mac($client) eq $targetMac ? 1 : 0;
}

sub liveMode {
	my $client = shift;
	return (eval { Slim::Player::Source::playmode($client) } || 'stop');
}

sub liveUrl {
	my ($client, $index) = @_;
	my $t = eval { Slim::Player::Playlist::track($client, $index) };
	return '' unless defined $t;
	return $t unless blessed $t;
	my $r = eval { $t->can('redir') && $t->redir };
	return (defined $r && length $r) ? $r : ($t->url // '');
}

sub livePosition {
	my $client = shift;
	return (eval { Slim::Player::Source::songTime($client) } || 0);
}

sub liveDuration {
	my $client = shift;
	return (eval { Slim::Player::Source::playingSongDuration($client) } || 0);
}

sub transportStateFor {
	my $mode = shift || 'stop';
	return $mode eq 'play' ? 'PLAYING' : $mode eq 'pause' ? 'PAUSED_PLAYBACK' : 'STOPPED';
}

sub transportState {
	my $client = shift;
	return 'TRANSITIONING' if $S{seeking};
	return transportStateFor(liveMode($client));
}

sub currentUri {
	my $client = shift;
	return $S{currentUri} if length $S{currentUri};
	return liveUrl($client);
}

sub durationFor {
	my ($client, $uri) = @_;
	my $m = getMeta($uri);
	return $m->{duration} if $m && defined $m->{duration};
	return liveDuration($client);
}

my (%META, @META_ORDER);
use constant META_MAX => 64;

sub setMeta {
	my ($uri, $meta) = @_;
	return unless defined $uri && length $uri;

	push @META_ORDER, $uri unless exists $META{$uri};
	$META{$uri} = $meta;
	_tellDuration($uri, $meta);

	my $guard = @META_ORDER;
	while (@META_ORDER > META_MAX && $guard-- > 0) {
		my $old = shift @META_ORDER;
		if ($old eq $S{currentUri} || $old eq $S{nextUri}) {
			push @META_ORDER, $old;
			next;
		}
		delete $META{$old};
	}
}

sub _tellDuration {
	my ($uri, $meta) = @_;
	my $secs = $meta && $meta->{duration} or return;
	return unless $secs > 0 && $uri =~ m{^https?://}i;
	return if $meta->{_durTold}{$uri}++;

	eval { Slim::Music::Info::setDuration($uri, $secs) };
	$log->warn("could not give LMS the duration of $uri: $@") if $@;
}

sub getMeta {
	my $uri = shift;
	return undef unless defined $uri && length $uri;
	return $META{$uri};
}

sub rekeyMeta {
	my ($old, $new) = @_;
	return unless defined $old && defined $new && length $old && length $new;
	return if $old eq $new;
	my $m = $META{$old} or return;
	setMeta($new, $m);
}

sub queuedIndex {
	my ($client, $uri) = @_;
	return -1 unless defined $uri && length $uri;
	my $n = eval { Slim::Player::Playlist::count($client) } || 0;
	my $i = liveIndex($client);
	return -1 unless $n == $i + 2;
	return (liveUrl($client, $i + 1) eq $uri) ? $i + 1 : -1;
}

sub queuedIsOurs { return queuedIndex(@_) >= 0 ? 1 : 0 }

sub releaseIfOwned {
	my ($reason, $force) = @_;
	$reason ||= '';
	return unless $S{owned};

	return if !$force && !$prefs->get('clearPlaylistOnDisconnect');

	my $client = targetClient();
	resetState();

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
