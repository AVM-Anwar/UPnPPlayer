# UPnPPlayer for Lyrion Music Server

Version 0.1.9 · © 2026 The Optimization Expert PLT, registration no. 201704000244 (LLP0010370-LGN), trading as AA Audio.\
All rights reserved. Free for personal, non-commercial use.

UPnPPlayer makes a player connected to Lyrion Music Server (LMS) appear on your network as a UPnP/DLNA
MediaRenderer, optionally with OpenHome. A UPnP control point such as JPLAY, mConnect or BubbleUPnP can then
send music to that player, including Tidal and Qobuz streams the control point supplies, with gapless playback.

The plugin is written entirely in Perl and runs inside LMS. There is nothing to compile and no extra program
to run.

## Status

This is an early release.

- Tested with LMS 9.1.1 on Windows, with a SqueezeLite player.
- Not yet tested on Linux, macOS, NAS systems or Docker. It uses only what LMS itself ships, so it is expected
  to work there; reports are welcome.
- Control points differ a great deal. If one does not work, see *Troubleshooting* and report what the log shows.

## Requirements

- Lyrion Music Server 9.0 or later.
- A player connected to LMS (SqueezeLite or any other).
- TCP ports 8200 and 8201 and UDP port 1900 open on the LMS machine if a firewall is on.

## Install

### From LMS (recommended)

1. Open the LMS web page (`http://<your-server>:9000`) and go to **Settings → Manage Plugins**.
2. Tick **UPnP Player** in the list of available plugins and click **Apply**. Confirm the warning about
   third-party plugins.
3. Click **Restart now**.
4. After the restart, *UPnP Player* is listed under **Active plugins**; open its settings there if needed.

If *UPnP Player* is not in the list, add this address under **Additional Repositories** at the bottom of the
same page, click **Apply**, and it will appear:

`https://raw.githubusercontent.com/AVM-Anwar/UPnPPlayer/main/repo.xml`

### Updates and removal

- New versions show under **Updated plugins available** on the Manage Plugins page; update, then
  **Restart now**. With **Update plugins automatically** on, LMS downloads them itself and uses them at the
  next restart.
- To remove the plugin, untick it, click **Apply**, then **Restart now**.

### Manual install

1. Copy the `UPnPPlayer` folder from the zip into a `Plugins` folder that LMS reads:

   | System | Folder |
   |---|---|
   | Windows | `C:\ProgramData\Lyrion\Cache\InstalledPlugins\Plugins\` |
   | Linux (package) | `/var/lib/squeezeboxserver/cache/InstalledPlugins/Plugins/` |
   | macOS | `~/Library/Caches/Lyrion/InstalledPlugins/Plugins/` |
   | Docker | `<config volume>/cache/InstalledPlugins/Plugins/` |

   The exact location can differ by installation; LMS shows its cache folder under
   Settings → Information.
2. Restart LMS.
3. Open **Settings → Manage Plugins** and check that *UPnP Player* is under **Active plugins**.

### After installing

The renderer is announced as **LMS UPnP Player** as soon as its player is connected to LMS.

**Docker:** discovery uses multicast, so run the container with host networking, or set *Advertise IP Address*
in the plugin settings.

## Settings

| Setting | What it does |
|---|---|
| UPnP Device Name | The name control points show. |
| Player to Control | *Automatic* uses the player running on the LMS machine itself, or the only player connected. With several players and none on the LMS machine, choose one. |
| HTTP Port / Event Port | 8200 and 8201. Change only if they are in use. |
| Advertise IP Address | Leave empty. Set it on a machine with several network adapters when control points cannot find the renderer. |
| Clear Playlist on Disconnect | Off by default. On: when the last control point unsubscribes, the player's playlist is cleared, which stops the music. Many control points unsubscribe when their app goes to the background. When LMS shuts down, a playlist set by a control point is always cleared, so it is not restored at the next start. |
| OpenHome | Off by default. Adds the OpenHome services for control points that use them (see below). |
| Full Format List | Off: the renderer says it accepts FLAC, WAV and MP3. On: also AIFF, PCM, MP4/AAC, Ogg and DSD. Turn on if a control point refuses or converts those formats. |
| No Discovery Replies While Playing | Off by default. On: searches from control points are not answered during playback, to keep network activity low. |
| Device Identity (UDN) | *Regenerate UDN* is for an LMS installation that was cloned from another machine. |

## UPnP AV and OpenHome

With **OpenHome off**, the renderer is a standard UPnP AV MediaRenderer: AVTransport, RenderingControl and
ConnectionManager. The control point sends one track and, for gapless playback, the next one. The control point
must stay running to keep the music going.

With **OpenHome on**, the renderer also offers Product, Playlist, Info, Time and Volume. The playlist (up to
1000 tracks) is kept by the plugin, is remembered across restarts, and keeps playing after the control point
is closed. A control point that only speaks UPnP AV can still take over at any time.

Inside LMS the plugin only ever places the playing track and the next track in the player's playlist. That is
what makes the hand-over gapless, and it is why LMS's own screen shows one or two tracks rather than the
whole queue.

## Troubleshooting

Logging is under Settings → Advanced → Logging, category `plugin.upnpplayer`. INFO is the default; DEBUG adds
every poll from the control point.

| What you see | What to check |
|---|---|
| The log says `No target player connected yet` | The player is not connected to LMS, or several players are connected and none is on the LMS machine: choose one in the settings. |
| The control point does not list the renderer | Firewall (UDP 1900, TCP 8200/8201); on a machine with several adapters set *Advertise IP Address*; Docker needs host networking. The log shows `M-SEARCH from ... answered` when a search arrives. |
| The renderer is listed but will not play | The log line `GENA SUBSCRIBE accepted ... user-agent="..." eventing=...` shows how the control point was recognised. Include it in a report. |
| Music stops when the control point app is closed | Expected with OpenHome off and a control point that drives playback itself. Turn OpenHome on if the control point supports it, and leave *Clear Playlist on Disconnect* off. |
| A short silence at gapless track changes with SqueezeLite on Windows | A SqueezeLite issue in its PortAudio output (the default on Windows), not in this plugin: SqueezeLite's debug log shows `pad with silence` at the same moment as `track start`. Its ALSA and PulseAudio outputs are not affected. |
| `slow handler (... ms, event loop was blocked)` in the log | A request took more than 50 ms inside LMS. Include the line in a report. |

## How it stays out of the way of playback

LMS runs in a single thread, so the plugin never waits for anything:

- every network connection is non-blocking;
- a reply that has to wait (the first event to JPLAY) is held open and answered later
  from an LMS event;
- requests are parsed with a single pass over the text, and replies that a control point polls every second are
  reused while nothing changed;
- the OpenHome playlist file is written only while nothing is playing.

## Known limitations

- IPv4 only.
- One renderer per LMS: one player is controlled at a time.
- A control point connected while the settings are saved must reconnect, because the renderer restarts.
- On Windows, the system's own SSDP service answers discovery probes sent directly to the machine's address;
  normal multicast discovery is not affected.

## Layout

```
UPnPPlayer/     the plugin: install.xml, *.pm, strings.txt, HTML/, images/, LICENSE.md
repo.xml        the plugin repository file LMS reads
```

## License

© 2026 The Optimization Expert PLT, registration no. 201704000244 (LLP0010370-LGN), trading as AA Audio.\
All rights reserved. Free for personal, non-commercial use.

Licensed under the [PolyForm Noncommercial License 1.0.0](LICENSE.md): free for personal and other
non-commercial use. Any commercial use, including shipping it in or with a product, needs a separate
licence from AA Audio: https://aa-audio.com.my/
