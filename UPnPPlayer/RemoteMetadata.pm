package Plugins::UPnPPlayer::RemoteMetadata;
# © 2026 The Optimization Expert PLT, registration no. 201704000244 (LLP0010370-LGN), trading as AA Audio.
# All rights reserved. Free for personal, non-commercial use.
# Artist/album/cover for LMS Now Playing (answers only for the target player).

use strict;
use warnings;

use Slim::Utils::Log;
use Slim::Formats::RemoteMetadata;
use Slim::Schema;
use Slim::Utils::Strings;

use Plugins::UPnPPlayer::State;

my $log = logger('plugin.upnpplayer');
my $registered;

sub init {
	return if $registered++;

	Slim::Formats::RemoteMetadata->registerProvider(
		match => qr/.*/,
		func  => \&_provide,
	);

	$log->info('remote metadata provider registered');
}

sub _provide {
	my ($client, $url) = @_;

	return {} unless Plugins::UPnPPlayer::State::isTarget($client);

	my $m = Plugins::UPnPPlayer::State::getMeta($url) or return {};

	my %data;
	for my $k (qw(title artist album cover)) {
		$data{$k} = $m->{$k} if defined $m->{$k} && length $m->{$k};
	}
	return {} unless %data;

	my $track = eval { Slim::Schema->objectForUrl({ url => $url }) };
	my $ct    = uc(($track && eval { $track->content_type }) || '');
	$data{type} = join ' ', grep { length } $ct, Slim::Utils::Strings::cstring($client, 'RADIO');
	return \%data;
}

1;
