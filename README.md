# SpotifyCarPlayProbe v0.0.2

Diagnostic-only version of the Spotify CarPlay probe. It preserves Spotify's actual
OS availability results and every original CarPlay template call/argument. It does
not change the interface, OS version, motion restrictions, or feature flags.

## Build

Use the existing Theos rootless workflow (GitHub Actions > Build tweak). The workflow
no longer presents a spoof option. If your existing v0.0.1 install required RootHide
conversion, use the same working conversion or your existing native RootHide Theos
toolchain. No change to the Spotify bundle filter or target architecture.

## Test (parked or with WinPlay)

1. Temporarily disable CarPlay26 and any other Spotify interface modifiers in Choicy,
   leaving the probe enabled for Spotify. This isolates stock Spotify behavior.
2. With CarPlay disconnected, fully quit Spotify. Launch Spotify on the iPhone;
   wait 15–20 seconds, then fully quit it again.
3. Connect CarPlay while the vehicle is parked (or use WinPlay for a first pass).
   Launch Spotify from CarPlay if it is not already running. Wait 15 seconds.
4. Visit each available tab, waiting 3–5 seconds per tab; open an album or playlist,
   return, open Now Playing, then return. Disconnect CarPlay.
5. Retrieve the new log (the v0.0.1 log is untouched):

   ```sh
   find /var/mobile/Containers/Data/Application -path '*/tmp/carplay_probe_v2.log' -print -exec cat {} \;
   ```

   If permission is denied, run the same command in an authorized root shell.
   Share only the v2 output. Repeat on the actual vehicle while parked if WinPlay
   behaves differently.

## Log format

- `pid` identifies a process, `seq` identifies the order events were assigned, `session` identifies a
  CarPlay connection for that process, and `phase` distinguishes startup,
  connected, and post-disconnect activity. LOADED also includes the Spotify app and build version.
- `GATE compiled` / `GATE objc`: failed original availability checks, with app
  image-relative address chains. Same check in distinct phases is recorded again.
- `VERSION_READ`: direct app calls to the OS version getters; these are not necessarily checks.
- `CLASS`: presence of the five newer CarPlay image-row classes.
- `TEMPLATE`: root/push/present requests and actual post-update section or tab
  shapes. Requests are not proof a presentation succeeded.
- `VISIBLE`: actual controller root, top, selected tab and presented modal
  sampled on main thread every 0.5 seconds, emitted only when identities change.
  Very short-lived transitions may be missed.
- `T1`, `T2`, etc.: process-local diagnostic IDs for correlating templates.
- `sections`, `items`, `classes`, `section_shape`: list structure, with a limit of
  160 scanned items and 12 section summaries per snapshot. Arbitrary content titles,
  search terms, artwork and account data are not logged.
- Log volume is bounded per process. A gate or event cap emits a limit marker.

The probe will not establish that any specific failed gate causes layout selection
without further evidence. The 0.0.2 source has not been built on an iOS SDK or tested
on a device in the assistant environment.
