package Plugins::UPnPPlayer::Settings;
# © 2026 The Optimization Expert PLT, registration no. 201704000244 (LLP0010370-LGN), trading as AA Audio.
# All rights reserved. Free for personal, non-commercial use.
# Settings page. Pref changes restart the endpoint (hooked in Plugin.pm).

use strict;
use warnings;

use base qw(Slim::Web::Settings);

use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Player::Client;

use Plugins::UPnPPlayer::Util qw(generateUuid);
use Plugins::UPnPPlayer::Renderer;

my $prefs = preferences('plugin.upnpplayer');
my $log   = logger('plugin.upnpplayer');

sub name { 'PLUGIN_UPNPPLAYER_SETTINGS' }
sub page { 'plugins/UPnPPlayer/settings/basic.html' }

sub prefs {
	return ($prefs, qw(friendlyName targetPlayer httpPort eventPort bindIp clearPlaylistOnDisconnect openHome fullProtocolInfo quietWhilePlaying));
}

sub handler {
	my ($class, $client, $params) = @_;

	if ($params->{regenUdn}) {
		my $old = $prefs->get('udn') || '(none yet)';
		my $new = 'uuid:' . generateUuid();
		$prefs->set('udn', $new);
		$log->warn("UDN regenerated via Settings page: $old -> $new");
		$params->{udnRegenerated} = 1;
	}

	if ($params->{saveSettings}) {
		$params->{"pref_$_"} = $params->{"pref_$_"} ? 1 : 0
			for qw(clearPlaylistOnDisconnect openHome fullProtocolInfo quietWhilePlaying);
	}

	$params->{currentUdn}  = $prefs->get('udn') || '(not yet generated)';
	$params->{upnpRunning} = Plugins::UPnPPlayer::Renderer::running();

	my $want = lc($prefs->get('targetPlayer') || 'auto');
	my @players = map { { mac => lc($_->macaddress || $_->id), name => $_->name } }
		sort { lc($a->name) cmp lc($b->name) } Slim::Player::Client::clients();

	if ($want ne 'auto' && !grep { $_->{mac} eq $want } @players) {
		push @players, { mac => $want, name => '(not connected)' };
	}
	$params->{playerList} = \@players;

	return $class->SUPER::handler($client, $params);
}

1;
