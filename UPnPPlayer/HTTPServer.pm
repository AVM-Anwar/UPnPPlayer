package Plugins::UPnPPlayer::HTTPServer;
# © 2026 The Optimization Expert PLT, registration no. 201704000244, trading as AA Audio.
# Licensed under the GNU General Public License version 2 (GPL-2.0); see LICENSE.txt.
#
# Web server inside LMS's event loop, without blocking it: serves the device and service descriptions and the icons,
# runs controllers' SOAP actions and passes event subscriptions to GENA.

use strict;
use warnings;

use Errno ();
use IO::Socket::INET;
use Time::HiRes ();

use Slim::Networking::IO::Select;
use Slim::Utils::Errno;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;

use Plugins::UPnPPlayer::Util qw(isWindows xmlEscape xmlUnescape parseSoapArgs decodeText httpDate);
use Plugins::UPnPPlayer::Descriptions;
use Plugins::UPnPPlayer::AVTransport;
use Plugins::UPnPPlayer::RenderingControl;
use Plugins::UPnPPlayer::ConnectionManager;
use Plugins::UPnPPlayer::OpenHome;
use Plugins::UPnPPlayer::GENA;

my $log   = logger('plugin.upnpplayer');
my $prefs = preferences('plugin.upnpplayer');

use constant {
	IDLE_SECONDS => 30,
	MAX_HEADER   => 32 * 1024,
	MAX_BODY     => 1024 * 1024,
	SLOW_MS      => 50,
};

my %STATUS = (
	100 => 'Continue', 200 => 'OK', 400 => 'Bad Request', 404 => 'Not Found',
	405 => 'Method Not Allowed', 411 => 'Length Required', 412 => 'Precondition Failed',
	413 => 'Payload Too Large', 431 => 'Request Header Fields Too Large', 500 => 'Internal Server Error',
);

my %IMAGE_MIME = (png => 'image/png', jpg => 'image/jpeg', jpeg => 'image/jpeg', svg => 'image/svg+xml');

my %SOAP_HANDLER = (
	AVTransport       => \&Plugins::UPnPPlayer::AVTransport::handle,
	RenderingControl  => \&Plugins::UPnPPlayer::RenderingControl::handle,
	ConnectionManager => \&Plugins::UPnPPlayer::ConnectionManager::handle,
);

my $SERVICE_RE = qr/AVTransport|RenderingControl|ConnectionManager|Product|Playlist|Info|Time|Volume/;

my %RAW_ARG = map { $_ => 1 } qw(CurrentURIMetaData NextURIMetaData Metadata);

my %POLLED = map { $_ => 1 } qw(GetPositionInfo GetTransportInfo GetMediaInfo GetVolume GetMute Time TransportState Volume Mute);
my %REPLY;

my %CTX;
my %LISTEN;
my %CONN;
my %IMAGES;

# listens on the HTTP and event ports
sub start {
	my ($class, %cfg) = @_;
	%CTX = %cfg;
	%REPLY = ();

	my $ok = 0;
	# listen on both ports; success means the HTTP port is open
	for my $port ($cfg{httpPort}, $cfg{eventPort}) {
		next if $LISTEN{$port};

		my $sock = IO::Socket::INET->new(
			Listen    => 16,
			LocalPort => $port,
			Proto     => 'tcp',
			ReuseAddr => isWindows() ? 0 : 1,
			Blocking  => 0,
		);

		if (!$sock) {
			$log->error("Could not listen on TCP port $port: $! (is it already in use? change it in the plugin settings)");
			next;
		}

		$sock->blocking(0);
		Slim::Networking::IO::Select::addRead($sock, \&_onAccept);
		$LISTEN{$port} = $sock;
		$ok++ if $port == $cfg{httpPort};

		$log->info("HTTP/SOAP/GENA listener started on port $port");
	}

	return $ok;
}

# closes all connections and listeners
sub stop {
	for my $c (values %CONN) { _close($c) }

	for my $port (keys %LISTEN) {
		my $sock = delete $LISTEN{$port};
		Slim::Networking::IO::Select::removeRead($sock);
		close($sock);
	}
}

# number of open listeners
sub listening { return scalar keys %LISTEN }

# advertised IP address
sub ip        { return $CTX{ip} }
# HTTP port
sub httpPort  { return $CTX{httpPort} }

# true if a socket call would have blocked
sub _wouldBlock {
	return ($! == EWOULDBLOCK || $! == EINTR || $!{EAGAIN} || $!{EWOULDBLOCK} || ($! + 0) == 10035) ? 1 : 0;
}

# accepts new connections
sub _onAccept {
	my $listen = shift;

	for (1 .. 8) {
		my $sock = $listen->accept or last;
		$sock->blocking(0);
		binmode($sock);

		my $c = {
			sock   => $sock,
			fd     => fileno($sock),
			peer   => (eval { $sock->peerhost } || '?'),
			in     => '',
			out    => '',
			state  => 'head',
			expect => 0,
		};
		$CONN{ $c->{fd} } = $c;

		Slim::Networking::IO::Select::addRead($sock, \&_onReadable);
		Slim::Utils::Timers::setTimer($sock, Time::HiRes::time() + IDLE_SECONDS, \&_idleTimeout);
	}
}

# closes a connection still open 30 s after it was accepted
sub _idleTimeout {
	my $sock = shift;
	my $c = $CONN{ fileno($sock) // -1 } or return;
	main::DEBUGLOG && $log->is_debug && $log->debug("closing idle connection from $c->{peer}");
	_close($c);
}

# closes a connection
sub _close {
	my $c = shift;
	return if $c->{closed}++;

	my $sock = $c->{sock};
	Slim::Utils::Timers::killTimers($sock, \&_idleTimeout);
	Slim::Networking::IO::Select::removeRead($sock);
	Slim::Networking::IO::Select::removeWrite($sock);
	delete $CONN{ $c->{fd} };
	close($sock);
}

# reads request data
sub _onReadable {
	my $sock = shift;
	my $c = $CONN{ fileno($sock) // -1 } or return;

	my $n = sysread($sock, my $buf, 65536);

	if (!defined $n) {
		return if _wouldBlock();
		return _close($c);
	}
	return _close($c) if $n == 0;

	return if $c->{state} eq 'busy';
	$c->{in} .= $buf;
	_parse($c);
}

# reads the request head and body, then dispatches it
sub _parse {
	my $c = shift;

	# head: wait for the blank line, then read method, path and headers
	if ($c->{state} eq 'head') {
		my $p = index($c->{in}, "\r\n\r\n");
		my $skip = 4;
		if ($p < 0) {
			$p = index($c->{in}, "\n\n");
			$skip = 2;
		}
		if ($p < 0) {
			return _error($c, 431 => 'Header too large') if length($c->{in}) > MAX_HEADER;
			return;
		}

		my $head = substr($c->{in}, 0, $p);
		substr($c->{in}, 0, $p + $skip, '');

		my ($line, @lines) = split /\r?\n/, $head;
		my ($method, $target) = ($line // '') =~ /^([A-Z][A-Z\-]*)\s+(\S+)\s+HTTP\/\d\.\d/
			or return _error($c, 400 => 'Bad Request');

		my %h;
		for my $l (@lines) {
			my ($k, $v) = split /:\s*/, $l, 2;
			$h{ lc $k } = $v if defined $k && defined $v;
		}

		(my $path = $target) =~ s{^https?://[^/]+}{};
		$path =~ s/\?.*$//;

		$c->{req} = { method => $method, path => $path, h => \%h, body => '' };
		$c->{state} = 'body';

		# body length: chunked, or Content-Length up to 1 MB
		my $te = lc($h{'transfer-encoding'} // '');
		if ($te =~ /chunked/) {
			$c->{chunked} = 1;
		}
		else {
			$c->{need} = $h{'content-length'} // 0;
			return _error($c, 400 => 'Bad Request') unless $c->{need} =~ /^\d+$/;
			return _error($c, 413 => 'Payload Too Large') if $c->{need} > MAX_BODY;
		}

		# answer Expect: 100-continue
		if (lc($h{expect} // '') eq '100-continue' && !$c->{expect}++) {
			$c->{out} .= "HTTP/1.1 100 Continue\r\n\r\n";
			_flush($c);
		}
	}

	# body: wait until all of it is in, then dispatch the request
	if ($c->{state} eq 'body') {
		if ($c->{chunked}) {
			my $body = _dechunk($c) // return;
			$c->{req}{body} = $body;
		}
		else {
			return if length($c->{in}) < $c->{need};
			$c->{req}{body} = substr($c->{in}, 0, $c->{need});
		}

		$c->{state} = 'busy';
		$c->{in} = '';
		_dispatch($c, delete $c->{req});
	}
}

# joins a chunked request body; undef until it is complete
sub _dechunk {
	my $c = shift;
	my $body = '';
	my $pos = 0;
	my $have = length $c->{in};

	# chunk size, then the chunk; a zero size ends the body
	while (1) {
		my $eol = index($c->{in}, "\r\n", $pos);
		return undef if $eol < 0;
		my ($size) = substr($c->{in}, $pos, $eol - $pos) =~ /^\s*([0-9a-fA-F]+)/ or do { _error($c, 400 => 'Bad Request'); return undef };
		$size = hex($size);
		$pos = $eol + 2;

		if ($size == 0) {
			my $end = index($c->{in}, "\r\n\r\n", $eol);
			return undef if $end < 0 && $have < $pos + 2;
			return $body;
		}

		return undef if $have < $pos + $size + 2;
		$body .= substr($c->{in}, $pos, $size);
		return _error($c, 413 => 'Payload Too Large') && undef if length($body) > MAX_BODY;
		$pos += $size + 2;
	}
}

# sends a plain-text error reply
sub _error {
	my ($c, $code, $msg) = @_;
	respond($c, $code, { 'Content-Type' => 'text/plain' }, "$msg\n");
	return 1;
}

# sends a reply and closes the connection
sub respond {
	my ($c, $code, $headers, $body, $isText) = @_;
	return if $c->{closed} || $c->{responded}++;

	$body = '' unless defined $body;
	utf8::encode($body) if $isText;

	my $head = "HTTP/1.1 $code " . ($STATUS{$code} || 'OK') . "\r\n"
		. 'Date: ' . httpDate() . "\r\n"
		. "Server: LMS UPnPPlayer/0.2.3 UPnP/1.0\r\n"
		. "Connection: close\r\n"
		. 'Content-Length: ' . length($body) . "\r\n";
	$head .= "$_: $headers->{$_}\r\n" for sort keys %{ $headers || {} };

	$c->{out} .= $head . "\r\n" . ($c->{headOnly} ? '' : $body);
	$c->{closeAfter} = 1;
	_flush($c);
}

# writes pending output; runs the after-reply action once all is sent
sub _flush {
	my $c = shift;
	my $sock = $c->{sock};

	# write what the socket takes; wait for it to be writable if it would block
	while (length $c->{out}) {
		my $n = syswrite($sock, $c->{out}, 65536);

		if (!defined $n) {
			if (_wouldBlock()) {
				if (!$c->{writing}++) {
					Slim::Networking::IO::Select::addWrite($sock, \&_onWritable);
				}
				return;
			}
			return _close($c);
		}
		substr($c->{out}, 0, $n, '');
	}

	# all written: stop waiting for writable
	if ($c->{writing}) {
		Slim::Networking::IO::Select::removeWrite($sock);
		$c->{writing} = 0;
	}
	# everything written: a caller waiting for that (GENA's first event after a SUBSCRIBE reply) goes now
	if ($c->{responded} && (my $sent = delete $c->{onSent})) {
		eval { $sent->() };
		$log->error("after-reply action failed: $@") if $@;
	}
	_close($c) if $c->{closeAfter};
}

# carries on writing
sub _onWritable {
	my $sock = shift;
	my $c = $CONN{ fileno($sock) // -1 } or return;
	_flush($c);
}

# routes a request, then sends the events it caused
sub _dispatch {
	my ($c, $req) = @_;

	my ($m, $path) = ($req->{method}, $req->{path});
	my $t0 = Time::HiRes::time();

	eval {
		# GET/HEAD: device description, service descriptions, icons
		if ($m eq 'GET' || $m eq 'HEAD') {
			$c->{headOnly} = 1 if $m eq 'HEAD';

			if ($path eq '/upnpplayer/description.xml') {
				_description($c);
			}
			elsif ($path =~ m{^/upnpplayer/($SERVICE_RE)\.xml$} && _enabled($1)) {
				respond($c, 200, { 'Content-Type' => 'text/xml; charset="utf-8"' },
					Plugins::UPnPPlayer::Descriptions::scpd($1), 1);
			}
			elsif ($path =~ m{^/upnpplayer/images/([\w.\-]+\.(?:png|jpg|jpeg|svg))$}) {
				_image($c, $1);
			}
			else {
				respond($c, 404, {}, '');
			}
		}
		# POST: a SOAP action
		elsif ($m eq 'POST' && $path =~ m{^/upnpplayer/($SERVICE_RE)$} && _enabled($1)) {
			_soap($c, $req, $1);
		}
		# SUBSCRIBE/UNSUBSCRIBE: event subscriptions
		elsif (($m eq 'SUBSCRIBE' || $m eq 'UNSUBSCRIBE') && $path =~ m{^/upnpplayer/(\w+)$}) {
			Plugins::UPnPPlayer::GENA::handle($c, $req, $m, $1);
		}
		# any other method on the plugin's paths
		elsif ($path =~ m{^/upnpplayer/}) {
			respond($c, 405, {}, '');
		}
		else {
			respond($c, 404, {}, '');
		}
	};

	# a handler error is logged and answered with 500
	if ($@) {
		$log->error("HTTP handler failed for $m $path: $@");
		respond($c, 500, {}, '');
	}

	# events this request caused go out now that it has been answered (or its reply is waiting for the audio)
	eval { Plugins::UPnPPlayer::LmsEvents::sendPending(); Plugins::UPnPPlayer::OpenHome::flush() };
	$log->error("event after $m $path failed: $@") if $@;

	# warn if this request blocked LMS for over 50 ms
	my $ms = (Time::HiRes::time() - $t0) * 1000;
	$log->warn(sprintf('slow handler (%.0f ms, event loop was blocked): %s %s', $ms, $m, $path))
		if $ms > SLOW_MS;
}

# true for a service that is switched on
sub _enabled {
	my $service = shift;
	return 1 unless Plugins::UPnPPlayer::Descriptions::isOpenHome($service);
	return $prefs->get('openHome') ? 1 : 0;
}

# sends the device description
sub _description {
	my $c = shift;

	respond($c, 200, { 'Content-Type' => 'text/xml; charset="utf-8"' },
		Plugins::UPnPPlayer::Descriptions::deviceDescription(
			ip           => $CTX{ip},
			httpPort     => $CTX{httpPort},
			eventPort    => $CTX{eventPort},
			udn          => $prefs->get('udn'),
			friendlyName => $prefs->get('friendlyName') || 'LMS UPnP Player',
			openHome     => $prefs->get('openHome') ? 1 : 0,
		), 1);

	$log->info("device description requested by $c->{peer}");
}

# sends an image from the plugin's images folder (read once)
sub _image {
	my ($c, $file) = @_;

	my $data = $IMAGES{$file};
	# read from the images folder the first time
	if (!defined $data && $CTX{imagesDir} && $file !~ /\.\./) {
		if (open(my $fh, '<:raw', "$CTX{imagesDir}/$file")) {
			local $/;
			$data = $IMAGES{$file} = <$fh>;
			close $fh;
		}
		else {
			$log->warn("image not found: $CTX{imagesDir}/$file");
		}
	}

	return respond($c, 404, {}, '') unless defined $data;

	my ($ext) = $file =~ /\.(\w+)$/;
	respond($c, 200, { 'Content-Type' => $IMAGE_MIME{ lc $ext } || 'application/octet-stream' }, $data);
}

# runs a SOAP action and sends its reply or fault
sub _soap {
	my ($c, $req, $service) = @_;

	# the action from the SOAPACTION header, else from the body
	my ($action) = ($req->{h}{soapaction} // '') =~ /#(\w+)"?\s*$/;
	if (!$action) {
		my $urn = Plugins::UPnPPlayer::Descriptions::serviceUrn($service);
		$urn =~ s/1$//;
		($action) = $req->{body} =~ /<(?:\w+:)?(\w+)\s[^>]*xmlns(?::\w+)?\s*=\s*"\Q$urn\E/;
	}

	return _fault($c, 401, 'Invalid Action') unless $action;

	# polled actions are logged at debug level only
	if ($POLLED{$action}) {
		main::DEBUGLOG && $log->is_debug && $log->debug("SOAP $service#$action from $c->{peer}");
	}
	else {
		main::INFOLOG && $log->is_info && $log->info("SOAP $service#$action from $c->{peer}");
	}

	# arguments decoded, except metadata, which is kept as sent
	my $args = parseSoapArgs($req->{body});
	for my $k (keys %$args) {
		next if $RAW_ARG{$k};
		$args->{$k} = decodeText(xmlUnescape($args->{$k}));
	}

	# run the action; events it causes wait until it has been answered
	my $handler = $SOAP_HANDLER{$service};
	my $res = eval {
		local $Plugins::UPnPPlayer::LmsEvents::IN_ACTION = 1;
		$handler ? $handler->($action, $args) : Plugins::UPnPPlayer::OpenHome::handle($service, $action, $args);
	};

	# a UPnP error becomes a fault with its code; anything else is 501
	if (my $err = $@) {
		if (ref $err eq 'HASH') {
			$log->info("SOAP $service#$action fault $err->{code} $err->{desc}");
			return _fault($c, $err->{code}, $err->{desc});
		}
		$log->error("SOAP $service#$action failed: $err");
		return _fault($c, 501, 'Action Failed');
	}

	# a reply waiting for the audio is sent later
	if (ref $res eq 'CODE') {
		$res->(sub { _soapReply($c, $service, $action, $_[0] || {}) });
		return;
	}

	_soapReply($c, $service, $action, $res);
}

# builds and sends the SOAP reply (reused for unchanged polled replies)
sub _soapReply {
	my ($c, $service, $action, $res) = @_;
	return if $c->{closed};

	my @keys;
	my %seen;
	# output arguments in the order the service description gives
	for my $k (@{ Plugins::UPnPPlayer::Descriptions::outOrder($service, $action) || [] }, sort keys %$res) {
		next if $seen{$k}++ || !exists $res->{$k};
		push @keys, $k;
	}

	my ($sig, $cached);
	# polled actions: reuse the last reply if nothing changed
	if ($POLLED{$action}) {
		$sig = join "\x00", map { ref $res->{$_} ? ${ $res->{$_} } : $res->{$_} // '' } @keys;
		$cached = $REPLY{"$service#$action"};
		undef $cached unless $cached && $cached->[0] eq $sig;
	}

	my $xml = $cached && $cached->[1];
	# build the SOAP envelope
	if (!defined $xml) {
		my $out = '';
		for my $k (@keys) {
			my $v = $res->{$k};
			$out .= "<$k>" . (ref $v ? $$v : xmlEscape($v)) . "</$k>";
		}
		my $urn = Plugins::UPnPPlayer::Descriptions::serviceUrn($service);
		$xml = qq{<?xml version="1.0"?>\n}
			. '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">'
			. "<s:Body><u:${action}Response xmlns:u=\"$urn\">$out</u:${action}Response></s:Body></s:Envelope>";
		utf8::encode($xml);
		$REPLY{"$service#$action"} = [ $sig, $xml ] if defined $sig;
	}

	if (main::DEBUGLOG && $log->is_debug) {
		$log->debug("  -> GetPositionInfo RelTime=$res->{RelTime}") if $action eq 'GetPositionInfo';
		$log->debug("  -> GetTransportInfo state=$res->{CurrentTransportState}") if $action eq 'GetTransportInfo';
	}

	respond($c, 200, { 'Content-Type' => 'text/xml; charset="utf-8"', EXT => '' }, $xml);
}

# sends a SOAP fault
sub _fault {
	my ($c, $code, $desc) = @_;

	respond($c, 500, { 'Content-Type' => 'text/xml; charset="utf-8"' },
		qq{<?xml version="1.0"?>\n}
		. '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">'
		. '<s:Body><s:Fault><faultcode>s:Client</faultcode><faultstring>UPnPError</faultstring>'
		. '<detail><UPnPError xmlns="urn:schemas-upnp-org:control-1-0">'
		. "<errorCode>$code</errorCode><errorDescription>" . xmlEscape($desc) . '</errorDescription>'
		. '</UPnPError></detail></s:Fault></s:Body></s:Envelope>', 1);
}

1;
