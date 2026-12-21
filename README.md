# ShadowCast

Mirror an iPhone's screen to a Chromecast on the same Wi-Fi. Personal-use
app, built without a Mac: code is written on Windows/Linux, compiled on a
cloud Mac (Codemagic), and sideloaded via AltStore with a free Apple ID.

**Target hardware:** iPhone 14 (iOS 27.2.1) → Chromecast with Google TV 4K
(model GZRNL). Design doc: `../DESIGN_MVP_PLAN.md`.

**Status: M2+M3 built, awaiting first on-TV test.** The full pipeline is
real: ScreenCaptureKit capture → VideoToolbox H.264 + AAC-LC encode →
hand-written MPEG-TS muxer (1 s HLS segments) → local HTTP server →
Google Cast SDK loads the stream on the TV via the Default Media
Receiver.

Milestone history:
- **M0 passed:** the GZRNL plays a live HLS stream served over plain HTTP
  from another device on the LAN via the Default Media Receiver
  (~6 s latency with 1 s segments; tuning is an open work item).
- **M1 passed on-device (2026-12-21):** sideloaded via AltStore with a
  free Apple ID; the system picker works, capture reaches Capturing,
  fps flows while using other apps, background capture works. The
  screen-recording entitlement survives free-team re-signing — no
  $99/yr developer account needed.
- **M2+M3:** encode/mux/serve + Cast integration (this build). The TS
  muxer's packet logic was mirror-tested off-device in Python against
  ffprobe/full decode (H.264 + AAC 48 kHz, aligned PTS).

## Architecture

```
iPhone (this app, iOS 27)
  ScreenCaptureKit ── full-display frames + app audio, in-process,
  │                   background modes: screen-capture, audio
  ├─ VideoEncoder   VideoToolbox H.264 High, preset bitrate, 1 s keyframes
  ├─ AudioEncoder   AAC-LC 128 kbps stereo 48 kHz, silence-fill
  ├─ StreamPipeline wires capture → encoders → muxer
  ├─ TSMuxer        hand-written MPEG-TS, 1 s HLS segments, ring buffer (8)
  ├─ StreamServer   NWListener HTTP server, /<token>/live.m3u8
  └─ CastManager    Google Cast sender, Default Media Receiver
        │
        │  TV pulls http://<iphone-ip>:8765/<token>/live.m3u8
        ▼
Chromecast with Google TV (GZRNL) — Default Media Receiver
```

Key choices:

- **ScreenCaptureKit, not ReplayKit.** iOS 27 captures full-display
  in-process via `SCContentSharingPicker` + `SCStream`; no broadcast
  extension, no 50 MB extension memory cap. All SCK code is wrapped in
  `#if canImport(ScreenCaptureKit)` because the Simulator SDK may omit it.
- **HLS-TS pulled by the TV**, because that's how Cast works and M0 proved
  it on the actual hardware. IP literal in the URL (Chromecasts don't
  resolve `.local` names for media).
- **XcodeGen** (`project.yml`) so the Xcode project is generated in CI —
  nobody needs a Mac to author it. The generated `.xcodeproj` is gitignored.
- **Cast SDK via Swift Package**: official
  `https://github.com/googlecast/google-cast-ios-sdk`, product
  `GoogleCastDynamic`, from 4.8.6 (verified current 2026-12-21).
  XcodeGen/SPM can occasionally link a dynamic framework without
  embedding it; the Codemagic packaging step checks
  `Frameworks/GoogleCast.framework` exists and copies it in if missing,
  then ad-hoc signs nested frameworks before the app.

## Build + install (Windows, no Mac)

The working lane is **Codemagic** (GitHub's `xcode-27` runner pool is
broken — jobs never get acquired). `codemagic.yaml` defines:

- **`ios-unsigned-ipa`** — runs automatically on push to `main`. Builds
  Release unsigned, embeds/checks the Cast framework, ad-hoc signs with
  the screen-recording entitlement, and produces `ShadowCast.ipa` as a
  downloadable artifact.
- **`ios-compile-check`** — manual-only duplicate compile (no IPA), so
  pushes don't burn free minutes twice.

Install: download `ShadowCast.ipa` from the Codemagic build artifacts
and sideload it with AltStore (see `SIDELOAD.md`). Free Apple ID limits
apply: 7-day expiry (AltStore auto-refreshes when it can reach
AltServer), max 3 sideloaded apps.

⚠️ **M3 watch item:** this is the first build with an embedded dynamic
framework (GoogleCast). AltStore re-signs the whole bundle, frameworks
included, so it *should* install and launch fine — but if the app
crashes instantly on launch or AltStore errors during signing, that's
the first suspect. Report the exact error.

## On-TV test checklist (M2+M3)

Phone and Chromecast on the same Wi-Fi, TV on.

1. Open ShadowCast. You should see the Cast button (top right) and
   "Cast: Not connected — tap the Cast button".
2. Tap **Start Mirroring** → confirm the system screen-sharing picker
   (full display; microphone off unless you want it).
3. Status should reach **Capturing**. Watch the stats:
   - *Encoded video* climbing (~30/s while the screen changes)
   - *HLS segments* "made" climbing ~1/second after the first ~2 s
   - *Encoded size* e.g. 720×1280-ish portrait (Balanced preset)
4. Tap the **Cast button** → pick your TV. (First time, iOS may ask
   for local-network permission — allow it. The Cast SDK may show an
   explanatory sheet first.)
5. Within a few seconds the TV should show your phone screen.
   **Expect ~4–6 s of delay** (M0 measured ~6 s; that's the receiver's
   HLS buffer, known and to be tuned later). Portrait phone screen =
   pillarboxed (black bars on the sides) — normal.
6. Try: scroll around, play a video with sound (audio should come from
   the TV), rotate the phone (picture should follow within ~2 s),
   leave ShadowCast and use another app (mirroring continues).
7. Tap **Stop** in ShadowCast: TV playback should stop but stay
   connected, so Start again reloads without re-picking the TV.
   Disconnect fully via the Cast button dialog if you want the TV back.

### If something's wrong, report this

- **Black screen on TV but Cast says Playing:** note the stats values
  (segments made, encoded frames) and whether audio plays.
- **No audio:** was the source app actually playing sound? Note
  *Encoded audio* count (it climbs even for silence — that's by design).
- **Stutter/buffering:** note the preset; try Low. Note how far the
  phone is from the router.
- **App crashes on launch / AltStore signing error:** exact error text
  (see the M3 watch item above — embedded framework is suspect #1).
- **Compile error in Codemagic:** send the `error:` lines or the
  `build.log` artifact.

### Isolate phone vs TV with VLC

While mirroring, the app shows a **Stream URL**
(`http://<phone-ip>:8765/<token>/live.m3u8`). Open that URL in VLC on
your PC (Media → Open Network Stream). If VLC shows your screen, the
phone pipeline is good and the problem is Cast/TV-side. If VLC also
fails, it's the phone pipeline — report the stats either way.

## Signing / install routes

**Current route — free Apple ID + AltStore sideloading (proven in M1).**
CI produces the IPA; AltStore signs it with a free Apple ID. The
screen-recording entitlement (`com.apple.developer.screen-recording` in
`App/ShadowCast.entitlements`) survived re-signing in the M1 spike.
Limits: 7-day expiry with auto-refresh, max 3 sideloaded apps.

**Fallback — paid Apple Developer Program ($99/yr) + TestFlight.**
Only needed if free signing breaks (e.g. the embedded Cast framework
refuses to re-sign). 90-day builds, all entitlements provisioned.

## Next milestones

- **M2+M3 validation:** on-TV test above; 10-minute soak; rotation and
  leave-the-app checks.
- **M4 — Audio sync + robustness.** A/V sync pass, stall recovery
  (reload at live edge), Wi-Fi IP changes, error states. Latency tuning:
  0.5 s segments and/or custom receiver buffer settings vs the ~6 s M0
  baseline.
- **M5 — Personal polish.** Presets persisted, diagnostics, icon,
  30-minute soak, battery/heat sanity.
- **M6 (optional) — Low latency.** Native Android TV receiver app on the
  GZRNL, direct LAN streaming, sub-second. Same capture/encode pipeline.

## Layout

```
ShadowCast/
├─ project.yml                  XcodeGen spec (generates the .xcodeproj)
├─ .github/workflows/
│  └─ ios-build.yml             CI compile check (xcode-27 runner)
├─ App/
│  ├─ ShadowCastApp.swift       @main SwiftUI entry
│  ├─ ContentView.swift         status UI, presets, Start/Stop
│  ├─ CaptureManager.swift      ScreenCaptureKit picker/stream/stats
│  ├─ QualityPreset.swift       Low/Balanced/High
│  ├─ StreamServer.swift        NWListener HTTP HLS server
│  ├─ VideoEncoder.swift        VideoToolbox H.264 encoder
│  ├─ AudioEncoder.swift        AAC-LC encoder + silence-fill
│  ├─ StreamPipeline.swift      capture → encoders → muxer wiring
│  ├─ TSMuxer.swift             MPEG-TS/HLS segmenter
│  ├─ CastManager.swift         Google Cast sender + Cast button
│  ├─ Info.plist                usage descriptions, Bonjour, bg modes
│  └─ ShadowCast.entitlements   screen-recording entitlement
└─ README.md
```
