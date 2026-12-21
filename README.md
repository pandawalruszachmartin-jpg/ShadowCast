# ShadowCast

Mirror an iPhone's screen to a Chromecast on the same Wi-Fi. Personal-use
app, built without a Mac: code is written on Windows/Linux, compiled on a
cloud Mac (GitHub Actions), and installed via TestFlight or sideloading.

**Target hardware:** iPhone 14 (iOS 27.2.1) → Chromecast with Google TV 4K
(model GZRNL). Design doc: `../DESIGN_MVP_PLAN.md`.

**Status: M1 skeleton.** Capture (ScreenCaptureKit), live frame stats, and
the local stream server are real. Encoding/HLS segments (M2) and Cast
playback (M3) are interface stubs with implementation plans in the code.

M0 already passed: the GZRNL plays a live HLS stream served over plain HTTP
from another device on the LAN via Google's Default Media Receiver
(~6 s latency with 1 s segments; tuning is an open work item).

## Architecture

```
iPhone (this app, iOS 27)
  ScreenCaptureKit ── full-display frames + app audio, in-process,
  │                   background modes: screen-capture, audio
  ├─ VideoEncoder   VideoToolbox H.264, preset bitrate, 1 s keyframes (M2)
  ├─ AudioEncoder   AAC-LC 128 kbps stereo 48 kHz (M2)
  ├─ TSMuxer        hand-written MPEG-TS, 1 s HLS segments, ring buffer (M2)
  ├─ StreamServer   NWListener HTTP server, /<token>/live.m3u8 (done)
  └─ CastManager    Google Cast sender, Default Media Receiver (M3)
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
- **Cast SDK not yet a dependency** (compile safety for the first check).
  Verified for M3: official Swift Package
  `https://github.com/googlecast/google-cast-ios-sdk`, product
  `GoogleCastDynamic`, 4.8.6+. The exact `project.yml` block is commented
  at the top of that file.

## Get the compile check running (Windows, no Mac)

You need: a GitHub account, Git for Windows (https://git-scm.com), and this
folder. macOS runner minutes are free on public repos and metered on
private ones — a public repo is fine here (no secrets in the code), or use
a private repo and watch the minutes.

1. On github.com, create a new repository named `ShadowCast`
   (no README/.gitignore — this folder already has them).
2. In PowerShell, from inside this `ShadowCast` folder:

```powershell
git init
git add .
git commit -m "ShadowCast M1 skeleton + CI compile check"
git branch -M main
git remote add origin https://github.com/<your-username>/ShadowCast.git
git push -u origin main
```

3. On GitHub, open the **Actions** tab. The push triggers **iOS Build**;
   you can also run it manually with **Run workflow** (`workflow_dispatch`).
4. Green check = the app compiles against the real iOS 27 SDK on Xcode 27.
   Red X = open the failed step; the full `build.log` is attached as a
   downloadable artifact. Send the error text back for a fix.

What M1 proves: the project generates, SwiftUI + ScreenCaptureKit +
Network code compiles for a generic iOS device, and the Info.plist /
entitlements are well-formed. It does **not** prove capture works on the
phone — that needs a signed build installed on the iPhone (next section),
and the Simulator can't test screen capture anyway.

## Signing / install routes

CI builds unsigned (`CODE_SIGNING_ALLOWED=NO`). Getting it on the phone:

**Route A — paid Apple Developer Program ($99/yr) + TestFlight (clean).**
CI signs and uploads with an App Store Connect API key; install via
TestFlight. 90-day builds, all entitlements provisioned properly. This is
the reliable path.

**Route B — free Apple ID + AltStore/SideStore sideloading.**
CI produces an unsigned IPA; AltStore (AltServer on the Windows PC) or
SideStore signs it with a free Apple ID. Limits: 7-day expiry with
auto-refresh, max 3 sideloaded apps, and restricted entitlements may be
stripped at sign time.

⚠️ **The open question:** ScreenCaptureKit on iOS 27 requires the
`com.apple.developer.screen-recording` entitlement (it's in
`App/ShadowCast.entitlements`; Apple's sample calls for a signing team).
Whether a free personal team can provision it is **unproven**. If sideloading
strips it, capture fails at runtime with a missing-entitlements error and
Route A becomes required, not optional. Worth one spike before paying.

## Next milestones

- **M2 — Encode + mux + serve.** VideoToolbox H.264 + AAC, TS muxer,
  real HLS segments from the phone. Validate by opening the stream URL
  in VLC; 10-minute soak.
- **M3 — Cast integration.** Add the Cast SDK package, Cast button,
  load the live URL on the GZRNL, full start/stop flow, leave-the-app test.
- **M4 — Audio sync + robustness.** A/V sync, rotation, stall recovery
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
│  ├─ VideoEncoder.swift        VideoToolbox H.264 (M2 stub)
│  ├─ AudioEncoder.swift        AAC-LC (M2 stub)
│  ├─ TSMuxer.swift             MPEG-TS/HLS segmenter (M2 stub)
│  ├─ CastManager.swift         Google Cast sender (M3 stub)
│  ├─ Info.plist                usage descriptions, Bonjour, bg modes
│  └─ ShadowCast.entitlements   screen-recording entitlement
└─ README.md
```
