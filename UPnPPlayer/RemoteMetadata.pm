package Plugins::UPnPPlayer::RemoteMetadata;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# Gives LMS the title, artist, album and cover of the tracks a controller sends, so LMS's Now Playing shows them.
# Answers only for tracks a controller sent and only for the target player; everything else is left to LMS and other plugins.

use strict;
use warnings;

use Slim::Utils::Log;
use Slim::Formats::RemoteMetadata;
use Slim::Schema;
use Slim::Utils::Strings;

use Plugins::UPnPPlayer::State;

my $log = logger('plugin.upnpplayer');
my $registered;

# matches only addresses with stored metadata; Perl before 5.18 cannot run this check inside a pattern and matches all
my $MATCH = $] >= 5.018 ? qr/^(?(?{ !_known($_) })(?!))/ : qr/.*/;

# registers the Now Playing metadata provider, once
sub init {
	return if $registered++;

	Slim::Formats::RemoteMetadata->registerProvider(
		match => $MATCH,
		func  => \&_provide,
	);

	$log->info('remote metadata provider registered');
}

# metadata stored for an address, or for the address it was redirected from; also LMS's track
sub _find {
	my $url = shift;
	my $track = eval { Slim::Schema->objectForUrl({ url => $url }) };
	my $m = Plugins::UPnPPlayer::State::getMeta($url);
	if (!$m && $track) {
		my $orig = eval { $track->can('redir') && $track->redir };
		$m = Plugins::UPnPPlayer::State::getMeta($orig) if defined $orig && length $orig;
	}
	return ($m, $track);
}

# true if the plugin has metadata for an address
sub _known {
	my $url = shift;
	return 0 unless defined $url && length $url;
	return 1 if Plugins::UPnPPlayer::State::getMeta($url);
	local ($@, $_);
	return (_find($url))[0] ? 1 : 0;
}

# title, artist, album and cover of the target player's track
sub _provide {
	my ($client, $url) = @_;

	return {} unless Plugins::UPnPPlayer::State::isTarget($client);

	my ($m, $track) = _find($url);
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
