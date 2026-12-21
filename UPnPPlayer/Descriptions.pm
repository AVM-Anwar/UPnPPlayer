package Plugins::UPnPPlayer::Descriptions;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# Builds the device description controllers read on discovery, and the description of each service and its actions.
# Lists the UPnP AV services, plus the OpenHome services when OpenHome is switched on.

use strict;
use warnings;

use Plugins::UPnPPlayer::Util qw(xmlEscape);

our %ACTION_OUT_ORDER;

our @AV_SERVICES = qw(AVTransport RenderingControl ConnectionManager);
our @OH_SERVICES = qw(Product Playlist Info Time Volume);
my %IS_OH = map { $_ => 1 } @OH_SERVICES;

# true for an OpenHome service name
sub isOpenHome { return $IS_OH{ $_[0] // '' } ? 1 : 0 }

# service type URN
sub serviceUrn {
	my $name = shift;
	return $IS_OH{$name} ? "urn:av-openhome-org:service:$name:1" : "urn:schemas-upnp-org:service:$name:1";
}

# builds a service description and records each action's output order
sub _scpd {
	my ($service, $actions, $vars) = @_;

	my $actionsXml = '';
	# each action with its arguments; the output argument order is kept for replies
	for my $a (@$actions) {
		my ($name, $args) = @$a;
		my $argsXml = '';
		my @out;
		for my $arg (@$args) {
			my ($argName, $dir, $var) = split /:/, $arg;
			$argsXml .= "<argument><name>$argName</name><direction>$dir</direction>"
				. "<relatedStateVariable>$var</relatedStateVariable></argument>";
			push @out, $argName if $dir eq 'out';
		}
		$ACTION_OUT_ORDER{$service}{$name} = \@out;
		$actionsXml .= "<action><name>$name</name><argumentList>$argsXml</argumentList></action>";
	}

	my $svXml = '';
	# each state variable, with its allowed values or range
	for my $sv (@{ $vars || [] }) {
		my ($name, $type, $o) = @$sv;
		$o ||= {};
		my $extra = '';
		if (my $vals = $o->{values}) {
			$extra .= '<allowedValueList>' . join('', map { "<allowedValue>$_</allowedValue>" } @$vals) . '</allowedValueList>';
		}
		if (my $r = $o->{range}) {
			$extra .= "<allowedValueRange><minimum>$r->[0]</minimum><maximum>$r->[1]</maximum>"
				. (defined $r->[2] ? "<step>$r->[2]</step>" : '') . '</allowedValueRange>';
		}
		$svXml .= '<stateVariable sendEvents="' . ($o->{events} ? 'yes' : 'no') . '">'
			. "<name>$name</name><dataType>$type</dataType>$extra</stateVariable>";
	}

	return qq{<?xml version="1.0"?>\n<scpd xmlns="urn:schemas-upnp-org:service-1-0">}
		. '<specVersion><major>1</major><minor>0</minor></specVersion>'
		. "<actionList>$actionsXml</actionList>"
		. (length $svXml ? "<serviceStateTable>$svXml</serviceStateTable>" : '')
		. '</scpd>';
}

my %BUILDER = (
	AVTransport       => \&_avTransport,
	RenderingControl  => \&_renderingControl,
	ConnectionManager => \&_connectionManager,
	Product           => \&_ohProduct,
	Playlist          => \&_ohPlaylist,
	Info              => \&_ohInfo,
	Time              => \&_ohTime,
	Volume            => \&_ohVolume,
);

my %SCPD;

# service description, built once
sub scpd {
	my $service = shift;
	return $SCPD{$service} ||= do {
		my $m = $BUILDER{$service} or return undef;
		$m->();
	};
}

# output argument order of an action
sub outOrder {
	my ($service, $action) = @_;
	scpd($service) unless $ACTION_OUT_ORDER{$service};
	return $ACTION_OUT_ORDER{$service} && $ACTION_OUT_ORDER{$service}{$action};
}

# AVTransport service description
sub _avTransport {
	my $I = 'InstanceID:in:A_ARG_TYPE_InstanceID';
	return _scpd('AVTransport',
		[
			[ 'SetAVTransportURI',     [$I, 'CurrentURI:in:AVTransportURI', 'CurrentURIMetaData:in:AVTransportURIMetaData'] ],
			[ 'SetNextAVTransportURI', [$I, 'NextURI:in:NextAVTransportURI', 'NextURIMetaData:in:NextAVTransportURIMetaData'] ],
			[ 'Play',   [$I, 'Speed:in:TransportPlaySpeed'] ],
			[ 'Pause',  [$I] ],
			[ 'Stop',   [$I] ],
			[ 'Seek',   [$I, 'Unit:in:A_ARG_TYPE_SeekMode', 'Target:in:A_ARG_TYPE_SeekTarget'] ],
			[ 'Next',   [$I] ],
			[ 'Previous', [$I] ],
			[ 'SetPlayMode', [$I, 'NewPlayMode:in:CurrentPlayMode'] ],
			[ 'GetTransportInfo',  [$I, 'CurrentTransportState:out:TransportState', 'CurrentTransportStatus:out:TransportStatus', 'CurrentSpeed:out:TransportPlaySpeed'] ],
			[ 'GetPositionInfo',   [$I, 'Track:out:CurrentTrack', 'TrackDuration:out:CurrentTrackDuration', 'TrackMetaData:out:CurrentTrackMetaData', 'TrackURI:out:CurrentTrackURI', 'RelTime:out:RelativeTimePosition', 'AbsTime:out:AbsoluteTimePosition', 'RelCount:out:RelativeCounterPosition', 'AbsCount:out:AbsoluteCounterPosition'] ],
			[ 'GetMediaInfo',      [$I, 'NrTracks:out:NumberOfTracks', 'MediaDuration:out:CurrentMediaDuration', 'CurrentURI:out:AVTransportURI', 'CurrentURIMetaData:out:AVTransportURIMetaData', 'NextURI:out:NextAVTransportURI', 'NextURIMetaData:out:NextAVTransportURIMetaData', 'PlayMedium:out:PlaybackStorageMedium', 'RecordMedium:out:RecordStorageMedium', 'WriteStatus:out:RecordMediumWriteStatus'] ],
			[ 'GetDeviceCapabilities', [$I, 'PlayMedia:out:PossiblePlaybackStorageMedia', 'RecMedia:out:PossibleRecordStorageMedia', 'RecQualityModes:out:PossibleRecordQualityModes'] ],
			[ 'GetTransportSettings',  [$I, 'PlayMode:out:CurrentPlayMode', 'RecQualityMode:out:CurrentRecordQualityMode'] ],
			[ 'GetCurrentTransportActions', [$I, 'Actions:out:CurrentTransportActions'] ],
		],
		[
			[ 'CurrentPlayMode', 'string', { values => [qw(NORMAL REPEAT_ONE REPEAT_ALL SHUFFLE SHUFFLE_NOREPEAT)] } ],
			[ 'RecordStorageMedium', 'string', { values => ['NOT_IMPLEMENTED'] } ],
			[ 'LastChange', 'string', { events => 1 } ],
			[ 'RelativeTimePosition', 'string' ],
			[ 'CurrentTrackURI', 'string' ],
			[ 'CurrentTrackDuration', 'string' ],
			[ 'CurrentRecordQualityMode', 'string', { values => ['NOT_IMPLEMENTED'] } ],
			[ 'CurrentMediaDuration', 'string' ],
			[ 'AbsoluteCounterPosition', 'i4' ],
			[ 'RelativeCounterPosition', 'i4' ],
			[ 'A_ARG_TYPE_InstanceID', 'ui4' ],
			[ 'AVTransportURI', 'string' ],
			[ 'TransportState', 'string', { values => [qw(STOPPED PAUSED_PLAYBACK PLAYING TRANSITIONING NO_MEDIA_PRESENT)] } ],
			[ 'CurrentTrackMetaData', 'string' ],
			[ 'NextAVTransportURI', 'string' ],
			[ 'PossibleRecordQualityModes', 'string', { values => ['NOT_IMPLEMENTED'] } ],
			[ 'CurrentTrack', 'ui4', { range => [0, 65535, 1] } ],
			[ 'AbsoluteTimePosition', 'string' ],
			[ 'NextAVTransportURIMetaData', 'string' ],
			[ 'PlaybackStorageMedium', 'string', { values => [qw(NONE UNKNOWN CD-DA HDD NETWORK)] } ],
			[ 'CurrentTransportActions', 'string' ],
			[ 'RecordMediumWriteStatus', 'string', { values => ['NOT_IMPLEMENTED'] } ],
			[ 'PossiblePlaybackStorageMedia', 'string', { values => [qw(NONE UNKNOWN CD-DA HDD NETWORK)] } ],
			[ 'AVTransportURIMetaData', 'string' ],
			[ 'NumberOfTracks', 'ui4', { range => [0, 65535] } ],
			[ 'A_ARG_TYPE_SeekMode', 'string', { values => [qw(REL_TIME ABS_TIME TRACK_NR)] } ],
			[ 'A_ARG_TYPE_SeekTarget', 'string' ],
			[ 'PossibleRecordStorageMedia', 'string', { values => ['NOT_IMPLEMENTED'] } ],
			[ 'TransportStatus', 'string', { values => [qw(OK ERROR_OCCURRED)] } ],
			[ 'TransportPlaySpeed', 'string', { values => ['1'] } ],
		],
	);
}

# RenderingControl service description
sub _renderingControl {
	my $I = 'InstanceID:in:A_ARG_TYPE_InstanceID';
	my $C = 'Channel:in:A_ARG_TYPE_Channel';
	return _scpd('RenderingControl',
		[
			[ 'SetVolume', [$I, $C, 'DesiredVolume:in:Volume'] ],
			[ 'GetVolume', [$I, $C, 'CurrentVolume:out:Volume'] ],
			[ 'SetMute',   [$I, $C, 'DesiredMute:in:Mute'] ],
			[ 'GetMute',   [$I, $C, 'CurrentMute:out:Mute'] ],
			[ 'ListPresets',  [$I, 'CurrentPresetNameList:out:PresetNameList'] ],
			[ 'SelectPreset', [$I, 'PresetName:in:A_ARG_TYPE_PresetName'] ],
		],
		[
			[ 'LastChange', 'string', { events => 1 } ],
			[ 'A_ARG_TYPE_Channel', 'string', { values => ['Master'] } ],
			[ 'A_ARG_TYPE_InstanceID', 'ui4' ],
			[ 'Volume', 'ui2', { range => [0, 100, 1] } ],
			[ 'Mute', 'boolean' ],
			[ 'PresetNameList', 'string', { values => ['FactoryDefaults'] } ],
			[ 'A_ARG_TYPE_PresetName', 'string', { values => ['FactoryDefaults'] } ],
		],
	);
}

# ConnectionManager service description
sub _connectionManager {
	return _scpd('ConnectionManager',
		[
			[ 'GetProtocolInfo', ['Source:out:SourceProtocolInfo', 'Sink:out:SinkProtocolInfo'] ],
			[ 'GetCurrentConnectionIDs', ['ConnectionIDs:out:CurrentConnectionIDs'] ],
			[ 'GetCurrentConnectionInfo', ['ConnectionID:in:A_ARG_TYPE_ConnectionID', 'RcsID:out:A_ARG_TYPE_RcsID', 'AVTransportID:out:A_ARG_TYPE_AVTransportID', 'ProtocolInfo:out:A_ARG_TYPE_ProtocolInfo', 'PeerConnectionManager:out:A_ARG_TYPE_ConnectionManager', 'PeerConnectionID:out:A_ARG_TYPE_ConnectionID', 'Direction:out:A_ARG_TYPE_Direction', 'Status:out:A_ARG_TYPE_ConnectionStatus'] ],
		],
		[
			[ 'SourceProtocolInfo', 'string' ],
			[ 'SinkProtocolInfo', 'string' ],
			[ 'CurrentConnectionIDs', 'string' ],
			[ 'A_ARG_TYPE_ConnectionStatus', 'string', { values => [qw(OK ContentFormatMismatch InsufficientBandwidth UnreliableChannel Unknown)] } ],
			[ 'A_ARG_TYPE_ConnectionManager', 'string' ],
			[ 'A_ARG_TYPE_Direction', 'string', { values => [qw(Input Output)] } ],
			[ 'A_ARG_TYPE_ProtocolInfo', 'string' ],
			[ 'A_ARG_TYPE_ConnectionID', 'i4' ],
			[ 'A_ARG_TYPE_AVTransportID', 'i4' ],
			[ 'A_ARG_TYPE_RcsID', 'i4' ],
		],
	);
}

# state variables that send events
sub _ev { return map { [ $_->[0], $_->[1], { events => 1, ($_->[2] ? (values => $_->[2]) : ()) } ] } @_ }
# state variables that do not send events
sub _nv { return map { [ $_->[0], $_->[1] ] } @_ }

# OpenHome Playlist service description
sub _ohPlaylist {
	return _scpd('Playlist',
		[
			[ 'Play', [] ], [ 'Pause', [] ], [ 'Stop', [] ], [ 'Next', [] ], [ 'Previous', [] ],
			[ 'SetRepeat', ['Value:in:Repeat'] ], [ 'Repeat', ['Value:out:Repeat'] ],
			[ 'SetShuffle', ['Value:in:Shuffle'] ], [ 'Shuffle', ['Value:out:Shuffle'] ],
			[ 'SeekSecondAbsolute', ['Value:in:A_ARG_Seconds'] ],
			[ 'SeekSecondRelative', ['Value:in:A_ARG_RelativeSeconds'] ],
			[ 'SeekId', ['Value:in:Id'] ], [ 'SeekIndex', ['Value:in:A_ARG_Index'] ],
			[ 'TransportState', ['Value:out:TransportState'] ], [ 'Id', ['Value:out:Id'] ],
			[ 'Read', ['Id:in:Id', 'Uri:out:A_ARG_Uri', 'Metadata:out:A_ARG_Metadata'] ],
			[ 'ReadList', ['IdList:in:A_ARG_IdList', 'TrackList:out:A_ARG_TrackList'] ],
			[ 'Insert', ['AfterId:in:Id', 'Uri:in:A_ARG_Uri', 'Metadata:in:A_ARG_Metadata', 'NewId:out:Id'] ],
			[ 'DeleteId', ['Value:in:Id'] ], [ 'DeleteAll', [] ],
			[ 'TracksMax', ['Value:out:TracksMax'] ],
			[ 'IdArray', ['Token:out:A_ARG_Token', 'Array:out:IdArray'] ],
			[ 'IdArrayChanged', ['Token:in:A_ARG_Token', 'Value:out:A_ARG_Changed'] ],
			[ 'ProtocolInfo', ['Value:out:ProtocolInfo'] ],
		],
		[
			_ev([ 'TransportState', 'string', [qw(Playing Paused Stopped Buffering)] ],
				[ 'Repeat', 'boolean' ], [ 'Shuffle', 'boolean' ], [ 'Id', 'ui4' ], [ 'IdArray', 'bin.base64' ],
				[ 'TracksMax', 'ui4' ], [ 'ProtocolInfo', 'string' ]),
			_nv([ 'A_ARG_Seconds', 'ui4' ], [ 'A_ARG_RelativeSeconds', 'i4' ], [ 'A_ARG_Index', 'ui4' ],
				[ 'A_ARG_Uri', 'string' ], [ 'A_ARG_Metadata', 'string' ], [ 'A_ARG_IdList', 'string' ],
				[ 'A_ARG_TrackList', 'string' ], [ 'A_ARG_Token', 'ui4' ], [ 'A_ARG_Changed', 'boolean' ]),
		],
	);
}

# OpenHome Product service description
sub _ohProduct {
	return _scpd('Product',
		[
			[ 'Manufacturer', ['Name:out:ManufacturerName', 'Info:out:ManufacturerInfo', 'Url:out:ManufacturerUrl', 'ImageUri:out:ManufacturerImageUri'] ],
			[ 'Model', ['Name:out:ModelName', 'Info:out:ModelInfo', 'Url:out:ModelUrl', 'ImageUri:out:ModelImageUri'] ],
			[ 'Product', ['Room:out:ProductRoom', 'Name:out:ProductName', 'Info:out:ProductInfo', 'Url:out:ProductUrl', 'ImageUri:out:ProductImageUri'] ],
			[ 'Standby', ['Value:out:Standby'] ], [ 'SetStandby', ['Value:in:Standby'] ],
			[ 'SourceCount', ['Value:out:SourceCount'] ], [ 'SourceXml', ['Value:out:SourceXml'] ],
			[ 'SourceIndex', ['Value:out:SourceIndex'] ], [ 'SetSourceIndex', ['Value:in:SourceIndex'] ],
			[ 'SetSourceIndexByName', ['Value:in:A_ARG_SourceName'] ],
			[ 'Source', ['Index:in:SourceIndex', 'SystemName:out:A_ARG_SourceName', 'Type:out:A_ARG_SourceType', 'Name:out:A_ARG_SourceName', 'Visible:out:A_ARG_SourceVisible'] ],
			[ 'Attributes', ['Value:out:Attributes'] ],
			[ 'SourceXmlChangeCount', ['Value:out:A_ARG_SourceXmlChangeCount'] ],
		],
		[
			_ev(map { [ $_, 'string' ] } qw(ManufacturerName ManufacturerInfo ManufacturerUrl ManufacturerImageUri
				ModelName ModelInfo ModelUrl ModelImageUri ProductRoom ProductName ProductInfo ProductUrl ProductImageUri)),
			_ev([ 'Standby', 'boolean' ], [ 'SourceIndex', 'ui4' ], [ 'SourceCount', 'ui4' ],
				[ 'SourceXml', 'string' ], [ 'Attributes', 'string' ]),
			_nv([ 'A_ARG_SourceName', 'string' ], [ 'A_ARG_SourceType', 'string' ],
				[ 'A_ARG_SourceVisible', 'boolean' ], [ 'A_ARG_SourceXmlChangeCount', 'ui4' ]),
		],
	);
}

# OpenHome Info service description
sub _ohInfo {
	return _scpd('Info',
		[
			[ 'Counters', ['TrackCount:out:TrackCount', 'DetailsCount:out:DetailsCount', 'MetatextCount:out:MetatextCount'] ],
			[ 'Track', ['Uri:out:Uri', 'Metadata:out:Metadata'] ],
			[ 'Details', ['Duration:out:Duration', 'BitRate:out:BitRate', 'BitDepth:out:BitDepth', 'SampleRate:out:SampleRate', 'Lossless:out:Lossless', 'CodecName:out:CodecName'] ],
			[ 'Metatext', ['Value:out:Metatext'] ],
		],
		[
			_ev([ 'TrackCount', 'ui4' ], [ 'DetailsCount', 'ui4' ], [ 'MetatextCount', 'ui4' ],
				[ 'Uri', 'string' ], [ 'Metadata', 'string' ], [ 'Duration', 'ui4' ],
				[ 'BitRate', 'ui4' ], [ 'BitDepth', 'ui4' ], [ 'SampleRate', 'ui4' ],
				[ 'Lossless', 'boolean' ], [ 'CodecName', 'string' ], [ 'Metatext', 'string' ]),
		],
	);
}

# OpenHome Time service description
sub _ohTime {
	return _scpd('Time',
		[ [ 'Time', ['TrackCount:out:TrackCount', 'Duration:out:Duration', 'Seconds:out:Seconds'] ] ],
		[ _ev([ 'TrackCount', 'ui4' ], [ 'Duration', 'ui4' ], [ 'Seconds', 'ui4' ]) ],
	);
}

# OpenHome Volume service description
sub _ohVolume {
	return _scpd('Volume',
		[
			[ 'Characteristics', ['VolumeMax:out:VolumeMax', 'VolumeUnity:out:VolumeUnity', 'VolumeSteps:out:VolumeSteps', 'VolumeMilliDbPerStep:out:VolumeMilliDbPerStep', 'BalanceMax:out:BalanceMax', 'FadeMax:out:FadeMax'] ],
			[ 'SetVolume', ['Value:in:Volume'] ], [ 'VolumeInc', [] ], [ 'VolumeDec', [] ],
			[ 'Volume', ['Value:out:Volume'] ],
			[ 'SetBalance', ['Value:in:Balance'] ], [ 'BalanceInc', [] ], [ 'BalanceDec', [] ],
			[ 'Balance', ['Value:out:Balance'] ],
			[ 'SetFade', ['Value:in:Fade'] ], [ 'FadeInc', [] ], [ 'FadeDec', [] ],
			[ 'Fade', ['Value:out:Fade'] ],
			[ 'SetMute', ['Value:in:Mute'] ], [ 'Mute', ['Value:out:Mute'] ],
			[ 'VolumeLimit', ['Value:out:VolumeLimit'] ],
		],
		[
			_ev([ 'Volume', 'ui4' ], [ 'Mute', 'boolean' ], [ 'Balance', 'i4' ], [ 'Fade', 'i4' ],
				[ 'VolumeLimit', 'ui4' ], [ 'VolumeMax', 'ui4' ], [ 'VolumeUnity', 'ui4' ], [ 'VolumeSteps', 'ui4' ],
				[ 'VolumeMilliDbPerStep', 'ui4' ], [ 'BalanceMax', 'ui4' ], [ 'FadeMax', 'ui4' ]),
		],
	);
}

# device description XML
sub deviceDescription {
	my %a = @_;

	my $services = '';
	# one entry per service (OpenHome services only when switched on)
	for my $name (@AV_SERVICES, ($a{openHome} ? @OH_SERVICES : ())) {
		my $idNs = $IS_OH{$name} ? 'urn:av-openhome-org:serviceId' : 'urn:upnp-org:serviceId';
		$services .= '<service>'
			. '<serviceType>' . serviceUrn($name) . '</serviceType>'
			. "<serviceId>$idNs:$name</serviceId>"
			. "<SCPDURL>/upnpplayer/$name.xml</SCPDURL>"
			. "<controlURL>/upnpplayer/$name</controlURL>"
			. "<eventSubURL>http://$a{ip}:$a{eventPort}/upnpplayer/$name</eventSubURL>"
			. '</service>';
	}

	# the device: name, maker, model, UDN, icons and services
	return qq{<?xml version="1.0" encoding="UTF-8"?>\n}
		. '<root xmlns="urn:schemas-upnp-org:device-1-0">'
		. '<specVersion><major>1</major><minor>0</minor></specVersion>'
		. "<URLBase>http://$a{ip}:$a{httpPort}/</URLBase>"
		. '<device>'
		. '<deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>'
		. '<friendlyName>' . xmlEscape($a{friendlyName}) . '</friendlyName>'
		. '<manufacturer>AA Audio</manufacturer>'
		. '<modelName>UPnPPlayer</modelName>'
		. '<modelDescription>LMS UPnP Endpoint to SqueezeLite</modelDescription>'
		. '<UDN>' . xmlEscape($a{udn}) . '</UDN>'
		. '<iconList>'
		. join('', map { "<icon><mimetype>image/png</mimetype><width>$_</width><height>$_</height><depth>32</depth><url>/upnpplayer/images/AA-icon-$_.png</url></icon>" } 335, 240, 120, 48)
		. '</iconList>'
		. "<serviceList>$services</serviceList>"
		. '</device></root>';
}

1;
