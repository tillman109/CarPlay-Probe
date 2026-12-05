# SpotifyCarPlayProbe v0.0.6 (RootHide)

Diagnostic-only version of the Spotify CarPlay probe. It preserves Spotify's actual
OS availability results and every original CarPlay template call/argument. It does
not change the interface, OS version, motion restrictions, or feature flags.

## Build

Use GitHub Actions > Build tweak. The workflow now clones the RootHide fork of
Theos and builds with `THEOS_PACKAGE_SCHEME = roothide`. It verifies that the
package architecture is `iphoneos-arm64e` before upload. Both arm64 and arm64e
Mach-O slices are retained. No separate RootHide conversion is intended.

v0.0.6 keeps the v0.0.3 native RootHide build and adds passive call-stack
correlation for template requests/updates, OS thread IDs, legacy row counts and
a runtime API availability matrix. All original app decisions are preserved.
v0.0.6 fixes the SDK name conflicts in the renderer helper functions. The v5 log names are unchanged. It also packages a separately
filtered renderer observer for CarPlayTemplateUIHost. No changes to CarPlay26
itself are required. The companion observer does not hook or modify UIKit.
It automatically records only structural geometry and coarse layout/appearance
changes. It uses the host's own cache/temporary paths and publishes fixed status
signals to the Spotify-side log; this is a diagnostic fallback, not a sandbox
bypass. Cross-process notifications are best effort and do not carry content.

## Test (parked or with WinPlay)

1. Keep CarPlay26 enabled for the renderer test. Disable unrelated Spotify interface
   modifiers in Choicy, leaving both probe modules enabled in their target processes.
2. Disconnect CarPlay and respring after installing so the existing renderer host is restarted.
3. With CarPlay disconnected, fully quit Spotify. Launch Spotify on the iPhone;
   wait 15–20 seconds, then fully quit it again.
4. Connect CarPlay while the vehicle is parked (or use WinPlay for a first pass).
   Launch Spotify from CarPlay if it is not already running. Wait 15 seconds.
5. Visit each available tab, waiting 3–5 seconds per tab; open an album or playlist,
   return, open Now Playing, then return. Disconnect CarPlay.
6. Retrieve the new logs (the earlier logs are untouched):

   ```sh
   find /var/mobile -type f \( -name carplay_probe_v5.log -o -name carplay_renderer_probe_v5.log \) -print -exec cat {} \; 2>/dev/null
   ```

   If the renderer file is not visible, the Spotify-side RENDERER_SIGNAL events may still provide status without a root password.
   Share the new v5 output. Repeat on the actual vehicle while parked if WinPlay
   behaves differently.

## Log format

- `pid` identifies a process, `seq` identifies the order events were assigned, `session` identifies a
  CarPlay connection for that process, and `phase` distinguishes startup,
  connected, and post-disconnect activity. LOADED also includes the Spotify app and build version.
- `tid`: the operating-system thread ID, for correlating records in the same process.
- `GATE compiled` / `GATE objc`: failed original availability checks, with app
  image-relative address chains. Same check in distinct phases is recorded again.
- `VERSION_READ`: direct app calls to the OS version getters; these are not necessarily checks.
- `CLASS`: presence of the five newer CarPlay image-row classes.
- `API`: checks whether old and newer row methods exist, without invoking them.
- `TEMPLATE_SITE`: the actual template operation, template ID, caller offset and deep stack.
- `TEMPLATE`: root/push/present requests and actual post-update section or tab
  shapes. Requests are not proof a presentation succeeded.
- `VISIBLE`: actual controller root, top, selected tab and presented modal
  sampled on main thread every 0.5 seconds, emitted only when identities change.
  Very short-lived transitions may be missed.
- `T1`, `T2`, etc.: process-local diagnostic IDs for correlating templates.
- `sections`, `items`, `classes`, `section_shape`: list structure, with a limit of
  160 scanned items and 12 section summaries per snapshot. `legacy_rows` records
  only image/title array lengths for the first 12 image rows (-1 means unavailable). Arbitrary content titles,
  search terms, artwork and account data are not logged.
- Log volume is bounded per process. A gate or event cap emits a limit marker.

The probe will not establish that any specific failed gate causes layout selection
without further evidence. The 0.0.6 source has not been built on an iOS SDK or tested
on a device in the assistant environment.

## Renderer log

- LOADED / REQUEST: host injection and explicit capture/query requests.
- RENDER: changed/forced snapshots, bounded view count, window and controller
  classes, coarse geometry, appearance style, layout signature and walk time.
  Sampling runs on the main thread twice per second for at most ten minutes per
  activation, recording only changes or explicit requests. Short transients may
  be missed. Walk time measures observation cost, not styling duration.
- RENDERER_SIGNAL: the Spotify-side process receives fixed Darwin notifications
  for renderer load, capture requests, write status and observed layout changes.
  The original CarPlay26 capture request/saved notifications are also monitored.
  A missing notification is not proof a report was not written.
- No arbitrary labels, artwork bytes, search terms, media titles or user content
  are collected. No root access is needed to read the Spotify log.
