# clipsync

**One clipboard across Linux, macOS, and iPhone.** Copy on any of them, paste on Linux. Copy on Linux, paste on the Mac. Text and photos, no keystroke, no app on the phone.

```
 iPhone ──(Universal Clipboard)──▶ Mac ◀──(SSH, both ways)──▶ Linux (Wayland)
```

The Mac is the gateway. Linux is the client. The iPhone needs nothing installed: Apple's own Universal Clipboard delivers to the Mac, and clipsync carries it the rest of the way. Works with any clipboard manager, or none.

## What you get

- **Linux ⇄ Mac**, text and PNG images, both directions, ~1s.
- **iPhone → Linux**, text and photos, automatic. Copy on the phone, a toast pops on Linux a few seconds later, paste.
- Photos are downscaled on the Mac to a 2560px long edge before crossing (a 12-megapixel JPEG becomes ~4MB instead of a 34MB PNG). Set `MAX_EDGE=0` for full resolution.
- Every transfer, error, and offline/online transition is logged. `clipsync-status` shows health at a glance.
- `clipsync-restore-image` puts the last incoming photo back if something on your desktop replaced it before you pasted.

**Linux → iPhone** goes through the Mac: copy on Linux, then paste on the
iPhone while it is near the Mac. Each new outgoing text or image briefly
asserts Mac user activity after setting its clipboard, because an awake but
idle Mac can suspend Handoff advertising. This can wake the Mac's display;
it does not unlock it or change its sleep settings. The phone fetches the
clipboard when you paste; clipsync does not write directly to iOS.

## Requirements

**Linux**: a Wayland session, `wl-clipboard` (`wl-copy`/`wl-paste`), OpenSSH, coreutils, systemd user services. Optional: `libnotify` for toasts, ImageMagick for dimensions in the log.

**Mac**: stock macOS. Remote Login enabled (System Settings → General → Sharing) with key-based SSH from the Linux box. The Mac must be awake with the user logged in — Universal Clipboard only resolves in the GUI session.

**iPhone**: signed into the same Apple ID as the Mac, with Handoff on (Settings → General → AirPlay & Handoff), Bluetooth and Wi-Fi on, within range of the Mac.

## Install

Set up an SSH alias for the Mac with connection multiplexing. The default poll interval is half a second. Reusing a connection avoids a new SSH handshake on each poll.

```
# ~/.ssh/config
Host mac
  HostName 192.168.1.20        # or a Tailscale name/IP
  User you
  ControlMaster auto
  ControlPath ~/.ssh/cm/%r@%h:%p
  ControlPersist 10m
  ServerAliveInterval 30
```
```
mkdir -p ~/.ssh/cm
ssh mac true      # confirm key auth works non-interactively
```

Then:

```
git clone https://github.com/nixfred/clipsync
cd clipsync
./install.sh mac              # Linux side: ~/.local/bin + systemd --user, starts the daemon
mac/install-mac.sh mac        # Mac side: the pull agent, installed over SSH — nothing to click
```

That's it. Copy something on the Mac and `wl-paste` on Linux.

On upgrades, run both installers. The Mac installer compiles the native
reader on the Mac when `swiftc` is available. The Linux client can still
use the older AppleScript reader if the Mac has not yet been upgraded.

### Optional: the primary-selection mirror

Many Wayland setups run `wl-paste --primary --watch wl-copy` so mouse-highlighted text is available to Ctrl+V. That one-liner has a side effect: the moment you click into an app to paste a photo, the click touches the primary selection and the mirror replaces the photo with whatever was highlighted — the photo "pastes once, then it's gone."

`primary-mirror` is a drop-in with two guards: it never mirrors an empty selection, and it never overwrites an image. Install it with `./install.sh mac --mirror` (a systemd user unit) and remove the old one-liner from your compositor's autostart. Trade-off: while an image is on the clipboard, highlighting text won't replace it — Ctrl+C will.

## Configuration

`~/.config/clipsync/config` (shell syntax; environment variables override):

| key | default | meaning |
|---|---|---|
| `MAC_HOST` | — | ssh alias of the Mac (required) |
| `POLL_SECS` | `0.5` | seconds between ticks, in addition to transfer time |
| `OFFLINE_BACKOFF_SECS` | `2` | seconds before retrying an unavailable Mac |
| `SSH_TIMEOUT_SECS` | `30` | hard deadline for each remote command or transfer; increase for slow links or large images |
| `CLIP_READ_TIMEOUT_SECS` | `3` | hard deadline for local clipboard reads, so a stalled application cannot block incoming phone copies |
| `MAX_EDGE` | `2560` | downscale phone photos to this long edge; `0` = full resolution |
| `MAX_BYTES` | `67108864` | hard cap on one clip (64MB); anything larger toasts and is skipped |
| `TOAST` | `1` | desktop notification when an image arrives |

Restart after changes: `systemctl --user restart clipsync`.

## Troubleshooting

Start here — the log names the cause:

```
journalctl --user -u clipsync -n 30 -o cat
clipsync-status
```

Lines look like `mac->linux furl-image 4769259B 0520b2b75d1f 1440x2560`.
Compare times, byte counts and hash prefixes across clients. The Linux
bridge omits text previews and photo filenames from its logs.

**Phone copies never reach the Mac.** Confirm the Mac is awake and near the
phone with Handoff, Wi-Fi and Bluetooth enabled. On a native installation,
compare `~/bin/ucwatch --cc` before and after copying on the phone. The count
should advance. Check `launchctl list com.clipsync.ucpull` and
`/tmp/ucwatch.err` on the Mac if the watcher stops updating.

**Photo arrives but is gone after one paste.** Something on your desktop is retaking the clipboard — usually a primary-selection mirror (see above) or a clipboard manager that re-copies. `clipsync-restore-image` brings it back; the mirror replacement fixes it for good.

**Pasted early and got the old clip.** A full-resolution photo takes a few seconds (Universal Clipboard handoff, then the transfer). Wait for the toast.

**Mac asleep or offline.** No iPhone clipboard can cross the bridge while the
Mac is unreachable. clipsync retries after 2s and resumes automatically once
the Mac returns. A connection attempt is capped at 3s; an established but stuck
remote command is capped at `SSH_TIMEOUT_SECS`. Check `clipsync-status` on each
Linux host to distinguish an offline gateway from an idle clipboard.
`clipsync-status` exits nonzero for an offline or stale bridge.

**Clipboard disappeared after a service restart or an app closed.** The bridge
checks whether Wayland still has a clipboard owner and restores the Mac's
current content if it does not. The saved hash and image caches alone must not
suppress that recovery. This also means clearing the local clipboard while
sync is running restores the remote clipboard.

## How it works

1. The Mac LaunchAgent checks the pasteboard change count every 250 ms.
   When it changes, the agent reads in the logged-in GUI session to trigger
   Universal Clipboard. Linux clients pause writes during this fetch. If
   another copy arrives mid-fetch, the watcher immediately processes it.
2. Each Linux client checks the published count over SSH. A new Mac or phone
   copy takes priority. The native reader checks the generation and sends
   raw PNG or UTF-8, including trailing newlines. A stale or pending read
   gets retried. File URL photos are converted on the Mac with `sips`.
3. When the remote item is settled, the client can push a new local copy.
   The Mac verifies the expected generation before writing. The client
   acknowledges only a single increment so a concurrent copy is read next.

## Limitations

- This mirrors the current item. Copies replaced before the next read may
  be skipped. Text, web links and images are supported. Arbitrary files,
  video and app-specific rich formats are not transferred as such.

- Wayland only on Linux (`wl-clipboard`). X11 would need `xclip`/`xsel` in three places — PRs welcome.
- Multiple Linux clients may connect directly to the same Mac. Each runs its
  own bridge, so one sleeping Linux host does not block another.
- The Mac has to be awake and logged in; Universal Clipboard does not work from a locked or sleeping Mac.
- Linux → iPhone requires the phone to fetch the Mac clipboard when pasting
  (see above); it is not a background write to iOS.

## License

MIT
