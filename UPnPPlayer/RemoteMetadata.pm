package Plugins::UPnPPlayer::RemoteMetadata;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# Gives LMS the title, artist, album and cover of the tracks a controller sends, so LMS's Now Playing shows them.
# Answers only for the target player; other players are left to LMS.

use strict;
use warnings;

use Slim::Utils::Log;
use Slim::Formats::RemoteMetadata;
use Slim::Schema;
use Slim::Utils::Strings;

use Plugins::UPnPPlayer::State;

my $log = logger('plugin.upnpplayer');
my $registered;

# registers the Now Playing metadata provider, once
sub init {
	return if $registered++;

	Slim::Formats::RemoteMetadata->registerProvider(
		match => qr/.*/,
		func  => \&_provide,
	);

	$log->info('remote metadata provider registered');
}

# title, artist, album and cover of the target player's track
sub _provide {
	my ($client, $url) = @_;

	return {} unless Plugins::UPnPPlayer::State::isTarget($client);

	# metadata stored for this address, or for the address it was redirected from
	my $track = eval { Slim::Schema->objectForUrl({ url => $url }) };
	my $m = Plugins::UPnPPlayer::State::getMeta($url);
	if (!$m && $track) {
		my $orig = eval { $track->can('redir') && $track->redir };
		$m = Plugins::UPnPPlayer::State::getMeta($orig) if defined $orig && length $orig;
	}
	return {} unless $m;

	# what is known, plus the format and "Radio" as the type
	my %data;
	for my $k (qw(title artist album cover)) {
		$data{$k} = $m->{$k} if defined $m->{$k} && length $m->{$k};
	}
	return {} unless %data;

	my $ct    = uc(($track && eval { $track->content_type }) || '');
	$data{type} = join ' ', grep { length } $ct, Slim::Utils::Strings::cstring($client, 'RADIO');
	return \%data;
}

1;
