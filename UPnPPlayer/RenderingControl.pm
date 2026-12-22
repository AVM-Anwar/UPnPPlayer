package Plugins::UPnPPlayer::RenderingControl;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# UPnP AV volume and mute: controllers set and read the target player's LMS volume (0-100) and mute.
# Also supplies the volume and mute that are sent to controllers in events.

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

# answers RenderingControl actions for the target player
sub handle {
	my ($action, $args) = @_;

	my $fn = $DISPATCH{$action} or soapFault(401, 'Invalid Action');
	return $fn->(undef, $args) if $action eq 'ListPresets' || $action eq 'SelectPreset';

	my $client = Plugins::UPnPPlayer::State::targetClient()
		or soapFault(501, 'Action Failed');

	return $fn->($client, $args);
}

# volume set for the player, 0-100, not LMS's fade level (LMS keeps it negative while muted)
sub _volume {
	my $client = shift;
	return int(abs($serverPrefs->client($client)->get('volume') || 0) + 0.5);
}

# 1 if the player is muted
sub _muted {
	my $client = shift;
	return $serverPrefs->client($client)->get('mute') ? 1 : 0;
}

# sets the player volume (0-100)
sub _setVolume {
	my ($client, $args) = @_;

	my $vol = $args->{DesiredVolume};
	soapFault(402, 'Invalid Args') unless defined $vol && $vol =~ /^\d+$/;
	$vol = 100 if $vol > 100;

	$Plugins::UPnPPlayer::LmsEvents::VOLUME_FROM = 'rc';
	$client->execute(['mixer', 'volume', $vol]);
	return {};
}

# current volume
sub _getVolume { return { CurrentVolume => _volume($_[0]) }; }

# mutes or unmutes the player
sub _setMute {
	my ($client, $args) = @_;
	my $mute = ($args->{DesiredMute} // '0') =~ /^(?:1|true)$/i ? 1 : 0;
	$Plugins::UPnPPlayer::LmsEvents::VOLUME_FROM = 'rc';
	$client->execute(['mixer', 'muting', $mute]);
	return {};
}

# current mute state
sub _getMute { return { CurrentMute => _muted($_[0]) }; }

# Volume and Mute for events
sub currentStateForEventing {
	my $client = shift;
	return [
		Volume => _volume($client),
		Mute   => _muted($client),
	];
}

1;
