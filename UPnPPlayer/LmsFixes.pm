package Plugins::UPnPPlayer::LmsFixes;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# Works around faults in older LMS versions; each fix is used only on the LMS versions that have the fault.

use strict;
use warnings;

use Slim::Utils::Log;
use Slim::Utils::Versions;

my $log = logger('plugin.upnpplayer');

# first LMS version that asks for the next track only once
use constant NEXT_TRACK_FIXED_IN => '9.0.2';

my $done;

# checks the running LMS version and puts in the fixes it needs
sub init {
	return if $done++;
	if (Slim::Utils::Versions->compareVersions(NEXT_TRACK_FIXED_IN, $::VERSION) > 0) {
		my $ok = _nextTrackOnce();
		$log->info("LMS $::VERSION: next track fix " . ($ok ? 'in use' : 'not possible, LMS code not as expected'));
	} else {
		$log->info("LMS $::VERSION: next track fix not needed");
	}
}

# LMS before 9.0.2 asks for the next track twice in _NextIfMore; lets one request through, and only if there is room for it
sub _nextTrackOnce {
	my $c = 'Slim::Player::StreamingController';
	my ($state, $get) = map { $c->can($_) } qw(_setStreamingState _getNextTrack);
	return 0 unless $state && $get && $c->can('_NextIfMore');

	no strict 'refs';
	no warnings 'redefine';

	# _NextIfMore starts with this call: note whether a request is allowed
	*{"${c}::_setStreamingState"} = sub {
		$_[0]{upnpplayerNext} = @{ $_[0]{songqueue} } < 2 if ((caller(1))[3] || '') eq "${c}::_NextIfMore";
		goto &$state;
	};
	# a request from _NextIfMore uses up that permission, all other requests pass untouched
	*{"${c}::_getNextTrack"} = sub {
		return if ((caller(1))[3] || '') eq "${c}::_NextIfMore" && !delete $_[0]{upnpplayerNext};
		goto &$get;
	};
	return 1;
}

1;