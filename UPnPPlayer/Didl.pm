package Plugins::UPnPPlayer::Didl;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# Reads track details (title, artist, album, cover, duration, format) from the DIDL-Lite metadata controllers send,
# fills gaps from the LMS library for local files, and builds DIDL-Lite to report tracks back to controllers.

use strict;
use warnings;

use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Network;
use Slim::Schema;

use Plugins::UPnPPlayer::Util qw(
	xmlEscape xmlUnescape decodeText extractElement extractAttr hmsToSeconds secondsToHms
);

my $log = logger('plugin.upnpplayer');

my %MIME = (
	flac => 'audio/flac', mp3 => 'audio/mpeg', wav => 'audio/wav',
	aif  => 'audio/x-aiff', aiff => 'audio/x-aiff',
	m4a  => 'audio/mp4',  aac => 'audio/aac',  ogg => 'audio/ogg',
	dsf  => 'audio/x-dsd', dff => 'audio/x-dsd',
);

# attributes of the res element for this address (else the first one)
sub _findRes {
	my ($didl, $uri) = @_;

	my ($first, $from) = (undef, 0);
	for (1 .. 16) {
		my ($url, $attrs, $next) = extractElement($didl, 'res', $from);
		last unless defined $attrs;
		$first = $attrs unless defined $first;
		return $attrs if defined $uri && decodeText(xmlUnescape($url)) eq $uri;
		$from = $next;
	}
	return $first;
}

# title, artist, album, cover, duration and format from DIDL-Lite
sub parse {
	my ($didl, $uri) = @_;

	my %meta = (
		title    => '',
		artist   => '',
		album    => '',
		cover    => '',
		uri      => $uri,
		duration => undef,
		mime     => '',
	);

	# read the fields from the DIDL-Lite; artist falls back to dc:creator
	if (defined $didl && length $didl) {
		my $field = sub {
			my ($v) = extractElement($didl, $_[0]);
			return defined $v ? decodeText(xmlUnescape($v)) : undef;
		};
		my $v;

		$v = $field->('dc:title');         $meta{title}  = $v if defined $v;
		$v = $field->('upnp:artist');      $meta{artist} = $v if defined $v;
		if (!length $meta{artist}) {
			$v = $field->('dc:creator');    $meta{artist} = $v if defined $v;
		}
		$v = $field->('upnp:album');       $meta{album}  = $v if defined $v;
		$v = $field->('upnp:albumArtURI'); $meta{cover}  = $v if defined $v;

		# duration and format from the res element for this address
		my $resAttrs = _findRes($didl, $uri);
		my $dur = extractAttr($resAttrs, 'duration');
		$meta{duration} = hmsToSeconds($dur) if length $dur;

		my $mime = (split /:/, extractAttr($resAttrs, 'protocolInfo'))[2];
		$meta{mime} = decodeText($mime) if defined $mime && $mime ne '*' && $mime =~ m{^[\w.+\-]+/[\w.+\-]+$};
	}

	# no title: use the file name from the address
	if (!length $meta{title}) {
		main::INFOLOG && $log->is_info && $log->info(
			"No/minimal metadata for $uri -- using filename-derived title "
			. '(expected with compact metadata, not an error)'
		);
		my $fallback = $uri;
		$fallback =~ s/\?.*$//;
		$fallback =~ s{.*/}{};
		$meta{title} = length $fallback ? $fallback : $uri;
	}

	# fill gaps from the LMS library for local files
	_fillFromLibrary(\%meta, $uri);

	return \%meta;
}

# fills in missing cover, album and artist from the LMS library for local files
sub _fillFromLibrary {
	my ($meta, $uri) = @_;
	return unless $uri =~ m{^file://}i;

	my $track = eval { Slim::Schema->objectForUrl({ url => $uri }) } or return;

	if (!length $meta->{cover}) {
		my $coverId = eval { $track->coverid };
		$meta->{cover} = artworkUrl($coverId) if $coverId;
	}
	if (!length $meta->{album}) {
		my $album = eval { $track->album };
		$meta->{album} = ($album && $album->title) || '' if $album;
	}
	if (!length $meta->{artist}) {
		$meta->{artist} = eval { $track->artistName } || '';
	}
}

# LMS address of a cover image
sub artworkUrl {
	my $coverId = shift or return '';
	my $port = preferences('server')->get('httpport');
	my $ip   = Slim::Utils::Network::serverAddr();
	return "http://$ip:$port/music/$coverId/cover.jpg";
}

# protocolInfo string for a track
sub protocolInfoFor {
	my ($uri, $mime) = @_;

	if (!$mime) {
		(my $path = $uri) =~ s/\?.*$//;
		my ($ext) = $path =~ /\.(\w+)$/;
		$mime = $MIME{ lc($ext || '') } || 'audio/*';
	}

	my $dlna = ($mime eq 'audio/mpeg' ? 'DLNA.ORG_PN=MP3;' : '')
		. 'DLNA.ORG_OP=01;DLNA.ORG_FLAGS=01700000000000000000000000000000';

	return "http-get:*:$mime:$dlna";
}

# DIDL-Lite for a track's metadata (built once)
sub build {
	my $meta = shift;
	return '' unless $meta && length $meta->{title};
	return $meta->{_didl} if defined $meta->{_didl};

	my $title  = xmlEscape($meta->{title});
	my $artist = xmlEscape($meta->{artist} || '');
	my $album  = xmlEscape($meta->{album}  || '');
	my $cover  = xmlEscape($meta->{cover}  || '');
	my $uri    = xmlEscape($meta->{uri}    || '');

	# optional tags only when there is a value
	my $artistTag = length $artist ? "<upnp:artist>$artist</upnp:artist><dc:creator>$artist</dc:creator>" : '';
	my $albumTag  = length $album  ? "<upnp:album>$album</upnp:album>" : '';
	my $coverTag  = length $cover  ? "<upnp:albumArtURI>$cover</upnp:albumArtURI>" : '';

	my $resTag = '';
	# the res element with format and duration
	if (length $uri) {
		my $durAttr = defined $meta->{duration}
			? ' duration="' . xmlEscape(secondsToHms($meta->{duration})) . '"' : '';
		my $pinfo = xmlEscape(protocolInfoFor($meta->{uri}, $meta->{mime}));
		$resTag = qq{<res protocolInfo="$pinfo"$durAttr>$uri</res>};
	}

	# built once and kept with the metadata
	return $meta->{_didl} = '<DIDL-Lite xmlns:dc="http://purl.org/dc/elements/1.1/" '
		. 'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/" '
		. 'xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/">'
		. '<item id="1" parentID="0" restricted="1">'
		. "<dc:title>$title</dc:title>$artistTag$albumTag$coverTag$resTag"
		. '<upnp:class>object.item.audioItem.musicTrack</upnp:class>'
		. '</item></DIDL-Lite>';
}

1;
