package Plugins::UPnPPlayer::RenderingControl;
# © 2026 The Optimization Expert PLT, registration no. 201704000244 (LLP0010370-LGN), trading as AA Audio.
# All rights reserved. Free for personal, non-commercial use.
# RenderingControl:1 volume/mute (LMS volume is already 0-100).

use strict;
use warnings;

use Slim::Utils::Prefs;

use Plugins::UPnPPlayer::Util qw(soapFault);
use Plugins::UPnPPlayer::State;

my $serverPrefs = preferences('server');

my %DISPATCH = (
	SetVolume     => \&_setVolume,
	GetVolume     => \&_getVolume,
	SetMute       => \&_setMute,
	GetMute       => \&_getMute,
	ListPresets   => sub { { CurrentPresetNameList => 'FactoryDefaults' } },
	SelectPreset  => sub { {} },
);

sub handle {
	my ($action, $args) = @_;

	my $fn = $DISPATCH{$action} or soapFault(401, 'Invalid Action');
	return $fn->(undef, $args) if $action eq 'ListPresets' || $action eq 'SelectPreset';

	my $client = Plugins::UPnPPlayer::State::targetClient()
		or soapFault(501, 'Action Failed');

	return $fn->($client, $args);
}

sub _volume {
	my $client = shift;
	return int(($client->volume || 0) + 0.5);
}

sub _muted {
	my $client = shift;
	return $serverPrefs->client($client)->get('mute') ? 1 : 0;
}

sub _setVolume {
	my ($client, $args) = @_;

	my $vol = $args->{DesiredVolume};
	soapFault(402, 'Invalid Args') unless defined $vol && $vol =~ /^\d+$/;
	$vol = 100 if $vol > 100;

	$client->execute(['mixer', 'volume', $vol]);
	return {};
}

sub _getVolume { return { CurrentVolume => _volume($_[0]) }; }

sub _setMute {
	my ($client, $args) = @_;
	my $mute = ($args->{DesiredMute} // '0') =~ /^(?:1|true)$/i ? 1 : 0;
	$client->execute(['mixer', 'muting', $mute]);
	return {};
}

sub _getMute { return { CurrentMute => _muted($_[0]) }; }

sub currentStateForEventing {
	my $client = shift;
	return [
		Volume => _volume($client),
		Mute   => _muted($client),
	];
}

1;
