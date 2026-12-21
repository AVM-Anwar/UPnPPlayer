package Plugins::UPnPPlayer::Settings;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# Plugin settings page in LMS: renderer name, target player, ports, advertised address, OpenHome and other options.
# Can make a new unique id; the renderer restarts once after the page is saved.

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

# settings page title string
sub name { 'PLUGIN_UPNPPLAYER_SETTINGS' }
# settings page template
sub page { 'plugins/UPnPPlayer/settings/basic.html' }

# settings shown on the page
sub prefs {
	return ($prefs, qw(friendlyName targetPlayer httpPort eventPort bindIp clearPlaylistOnDisconnect openHome fullProtocolInfo));
}

# handles the page; the renderer restarts once after all settings are saved
sub handler {
	my ($class, $client, $params) = @_;

	# all settings this page changes are saved first; the endpoint then restarts once
	my $result = do {
		local $Plugins::UPnPPlayer::Renderer::SAVING = 1;
		$class->_handle($client, $params);
	};
	Plugins::UPnPPlayer::Renderer->restartIfNoted;
	return $result;
}

# new UDN on request; fills in the player list for the page
sub _handle {
	my ($class, $client, $params) = @_;

	# the "new unique id" button
	if ($params->{regenUdn}) {
		my $old = $prefs->get('udn') || '(none yet)';
		my $new = 'uuid:' . generateUuid();
		$prefs->set('udn', $new);
		$log->warn("UDN regenerated via Settings page: $old -> $new");
		$params->{udnRegenerated} = 1;
	}

	# unticked checkboxes are saved as 0
	if ($params->{saveSettings}) {
		$params->{"pref_$_"} = $params->{"pref_$_"} ? 1 : 0
			for qw(clearPlaylistOnDisconnect openHome fullProtocolInfo);
	}

	$params->{currentUdn}  = $prefs->get('udn') || '(not yet generated)';
	$params->{upnpRunning} = Plugins::UPnPPlayer::Renderer::running();

	# player list for the page; a chosen player that is not connected is still shown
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
