package Plugins::UPnPPlayer::ConnectionManager;
# © 2026 The Optimization Expert PLT, registration no. 201704000244 (LLP0010370-LGN), trading as AA Audio.
# All rights reserved. Free for personal, non-commercial use.
# ConnectionManager:1. The short sink list is the default: widening it broke JPLAY eventing.

use strict;
use warnings;

use Slim::Utils::Prefs;

use Plugins::UPnPPlayer::Util qw(soapFault);

my $prefs = preferences('plugin.upnpplayer');

my $SINK =
	'http-get:*:audio/flac:*,'
	. 'http-get:*:audio/x-flac:*,'
	. 'http-get:*:audio/wav:*,'
	. 'http-get:*:audio/mpeg:*';

my $SINK_FULL = join ',', map { "http-get:*:audio/$_:*" } qw(
	flac x-flac wav x-wav mpeg x-aiff aiff L16 L24 mp4 x-m4a aac ogg x-ogg
	dsf x-dsf dff x-dff x-dsd
);

sub sinkProtocolInfo {
	return $prefs->get('fullProtocolInfo') ? $SINK_FULL : $SINK;
}

my %DISPATCH = (
	GetProtocolInfo          => sub { { Source => '', Sink => sinkProtocolInfo() } },
	GetCurrentConnectionIDs  => sub { { ConnectionIDs => '0' } },
	GetCurrentConnectionInfo => sub {
		{
			RcsID                 => -1,
			AVTransportID         => 0,
			ProtocolInfo          => '',
			PeerConnectionManager => '',
			PeerConnectionID      => -1,
			Direction             => 'Input',
			Status                => 'OK',
		}
	},
);

sub handle {
	my ($action, $args) = @_;
	my $fn = $DISPATCH{$action} or soapFault(401, 'Invalid Action');
	return $fn->();
}

1;
