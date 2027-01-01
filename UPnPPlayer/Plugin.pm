package Plugins::UPnPPlayer::Plugin;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# Plugin entry point: declares the settings and their defaults and creates the renderer's unique id on first run;
# starts the renderer when LMS starts and stops it when LMS shuts down.

use strict;
use warnings;

use base qw(Slim::Plugin::Base);

use Slim::Utils::Log;
use Slim::Utils::Prefs;

use Plugins::UPnPPlayer::Util qw(generateUuid);
use Plugins::UPnPPlayer::State;
use Plugins::UPnPPlayer::Renderer;
use Plugins::UPnPPlayer::LmsEvents;
use Plugins::UPnPPlayer::LmsFixes;
use Plugins::UPnPPlayer::RemoteMetadata;
use Plugins::UPnPPlayer::Settings;

our $log = Slim::Utils::Log->addLogCategory({
	'category'     => 'plugin.upnpplayer',
	'defaultLevel' => 'INFO',
	'description'  => 'PLUGIN_UPNPPLAYER',
});

our $prefs = preferences('plugin.upnpplayer');

$prefs->init({
	udn          => undef,
	friendlyName => 'LMS UPnP Player',

	targetPlayer => 'auto',

	httpPort  => 8200,
	eventPort => 8201,

	bindIp => '',

	clearPlaylistOnDisconnect => 0,

	openHome          => 0,
	fullProtocolInfo  => 0,
});

$prefs->setValidate({ validator => 'intlimit', low => 1024, high => 65535 }, qw(httpPort eventPort));
$prefs->setValidate(sub { defined $_[1] && $_[1] =~ /^(?:\d{1,3}(?:\.\d{1,3}){3})?$/ }, 'bindIp');

# plugin name string
sub getDisplayName { 'PLUGIN_UPNPPLAYER' }

# sets up the settings page, UDN and setting hooks, then starts the renderer
sub initPlugin {
	my $class = shift;
	$class->SUPER::initPlugin(@_);

	if (main::WEBUI) {
		Plugins::UPnPPlayer::Settings->new;
	}

	if (!$prefs->get('udn')) {
		$prefs->set('udn', 'uuid:' . generateUuid());
	}


	$prefs->setChange(sub { Plugins::UPnPPlayer::Renderer->scheduleRestart },
		qw(udn friendlyName targetPlayer httpPort eventPort bindIp openHome fullProtocolInfo));

	Plugins::UPnPPlayer::RemoteMetadata->init;
	Plugins::UPnPPlayer::LmsFixes->init;
	Plugins::UPnPPlayer::LmsEvents->init;
	Plugins::UPnPPlayer::Renderer->init;

	Plugins::UPnPPlayer::Renderer->start;

	$log->info('UPnPPlayer 0.2.5 (Perl) initialised, UDN=' . $prefs->get('udn'));

	return 1;
}

# stops the renderer and LMS event handling
sub shutdownPlugin {
	my $class = shift;
	Plugins::UPnPPlayer::Renderer->shutdown;
	Plugins::UPnPPlayer::LmsEvents->shutdown;
}

1;
