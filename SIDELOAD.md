# ShadowCast — free sideload install (Windows)

Goal: get the M1 build onto Zach's iPhone 14 (iOS 27.2.1) with a **free
Apple ID**, and answer one question: **does the ScreenCaptureKit
screen-recording entitlement survive free-team re-signing?** Everything
else (7-day refresh etc.) is secondary to that spike.

**Chosen tool: AltStore Classic** (AltServer on the Windows PC).
Why not SideStore: SideStore's on-device refresh is nicer long-term, but
it needs extra setup (pairing file via JitterbugPair + a WireGuard VPN
tunnel that must be on), and it is known to drop some entitlements when
re-signing with a free Apple ID (e.g. increased-memory-limit, SideStore
0.7). AltStore Classic 2.2+ has the best track record of carrying
entitlements over. For an entitlement spike, AltStore gives the cleanest
signal. If the spike passes and the weekly PC-refresh gets annoying,
SideStore can be revisited.

> ⚠️ **Honest prognosis:** a Nov 2026 Apple Developer Forums report says
> automatic provisioning with a Personal Team *fails* for
> `com.apple.developer.screen-recording` ("not found and could not be
> included in profile"). So there is a real chance this spike fails —
> either AltStore can't create the provisioning profile, or it strips the
> entitlement and capture dies at runtime with
> `SCStreamError.missingEntitlements` (-3803). That is exactly what we're
> testing, cheaply, before paying $99/yr. See "What each outcome means".

## What you need

- Windows PC on the same Wi-Fi as the iPhone (for refreshes; first
  install is over USB).
- A free Apple ID. Your normal one works; some people use a secondary
  one for sideloading. Either way it must be an account you can sign in
  with — if you don't have one, create it at appleid.apple.com first.
- A USB cable that carries data (Lightning for iPhone 14).
- The `ShadowCast.ipa` from Codemagic (step 1).

Free-account limits (Apple's, whichever tool): apps expire after
**7 days** unless refreshed, max **3 sideloaded apps** active at once
(AltStore itself counts as one, so ShadowCast + 1 spare), max
**10 App IDs per 7 days** (each new app/extension burns one — don't
install a pile of test IPAs the same week).

## Step 1 — Get the IPA from Codemagic

1. Push the updated `codemagic.yaml` (it now has an
   `ios-unsigned-ipa` workflow) — or start that workflow manually in
   Codemagic on `main`.
2. When it's green, download the **`ShadowCast.ipa`** artifact from the
   build page. Put it somewhere easy, e.g. `Downloads\ShadowCast.ipa`.

The IPA is unsigned except for an ad-hoc signature that carries the
screen-recording entitlement, so AltStore can see and request it when it
re-signs. Don't unzip or modify it.

## Step 2 — Install AltServer on Windows (one time)

1. Install **iTunes** and **iCloud from Apple's website** — *not* the
   Microsoft Store versions, which AltServer cannot use. If you have the
   Store versions, uninstall them first, then install Apple's.
   (iCloud for Windows: the current Apple download page may push the
   Store version; AltStore's docs link an older Apple-hosted installer
   that still works — follow altstore.io's Windows instructions.)
2. Download **AltServer for Windows** from altstore.io, extract
   `AltInstaller.zip`, run `Setup.exe`.
3. Launch AltServer (run as administrator if it misbehaves). It lives in
   the system tray (arrow by the clock). Allow it through Windows
   Firewall on private networks if asked.

## Step 3 — Install AltStore on the iPhone (one time)

1. Plug the iPhone into the PC with the cable, unlock it, tap **Trust**
   if prompted, enter passcode.
2. Open iTunes, select the iPhone, tick **Sync with this iPhone over
   Wi-Fi**, click **Apply**. (This is what lets refreshes happen
   wirelessly later.)
3. Click the AltServer tray icon → **Install AltStore** → your iPhone.
4. Enter your Apple ID email + password. (AltStore sends these to Apple
   for authentication; if you use two-factor, expect a code prompt.)
5. Wait for the "AltStore installed" notification. If the icon doesn't
   appear, restart the iPhone.

## Step 4 — Developer Mode + trust (one time, on iPhone)

1. **Trust your developer cert:** Settings → General → VPN & Device
   Management → under Developer App, tap your Apple ID email → **Trust**
   → **Trust** again.
2. **Developer Mode:** Settings → Privacy & Security → Developer Mode
   (scroll to the bottom; it only appears after a sideloaded app is on
   the device) → turn on → **Restart** → after reboot tap **Turn On**,
   enter passcode.

## Step 5 — Install ShadowCast

1. Get `ShadowCast.ipa` onto the iPhone: easiest is to save it in the
   Files app (AirDrop doesn't exist on Windows — use iCloud Drive from
   the PC browser, or email it to yourself and save the attachment).
   Alternatively, with the phone plugged in: Shift+click the AltServer
   tray icon → **Sideload .ipa** → pick the file on the PC.
2. Open **AltStore** on the iPhone → **My Apps** → **+** → choose
   `ShadowCast.ipa`. Sign in with the same Apple ID if asked.
   AltServer must be running on the PC and reachable (USB or same Wi-Fi)
   while it signs and installs.
3. ShadowCast should appear on the Home Screen. Open it.

## Step 6 — The entitlement spike checklist

This is the whole point. Go in order and note exactly where it breaks:

- [ ] **App launches** to the ShadowCast status UI (no crash, no
      "Untrusted Developer" — if that appears, redo Step 4.1).
- [ ] Tap **Start mirroring**. Does the **system content-sharing
      picker** appear? (If nothing happens or you get an error
      immediately, note the exact message/state text in the UI.)
- [ ] In the picker, choose **full display / entire screen** and
      confirm. iOS may show a screen-recording consent prompt — allow it.
- [ ] **Frame counter starts moving** and fps/resolution show real
      numbers (native iPhone resolution, ~30 fps). This is the pass
      signal: capture is actually delivering frames, which means the
      entitlement survived.
- [ ] **Leave the app** (Home / switch to another app for 30+ seconds),
      then come back. Counter should have kept climbing — background
      capture (`screen-capture` background mode) works.
- [ ] Tap **Stop**. State returns to idle cleanly.
- [ ] Note the **stream URL** shown in the UI — M2 will serve real
      segments there; for now it just proves the server starts.

Report back: which boxes passed, and the exact error text/state for the
first one that didn't.

## Refresh / expiry management

- The signature lasts **7 days**. AltStore refreshes automatically in
  the background **while AltServer is running on the PC and both are on
  the same Wi-Fi**. Leave AltServer running (it can start with Windows)
  and open AltStore occasionally; you can also tap **Refresh All** in
  My Apps manually before day 7.
- If it does expire, ShadowCast won't open ("Unable to Verify App" or
  it just fails to launch). Nothing is lost — refresh/reinstall with the
  same Apple ID and it comes back.
- Keep the sideloaded-app count ≤ 3 (AltStore + ShadowCast leaves one
  slot). Deactivate unused apps in AltStore instead of deleting.
- Every *new* app you sideload burns one of 10 App IDs/week. Reinstalls
  of ShadowCast reuse its App ID, so iterating on ShadowCast is cheap.

## Troubleshooting

| Symptom | Likely cause | Fix / meaning |
|---|---|---|
| AltServer doesn't see the iPhone | Store versions of iTunes/iCloud, untrusted cable connection, Wi-Fi sync off | Install Apple's iTunes/iCloud, unlock + Trust, enable Wi-Fi sync in iTunes, restart AltServer |
| Install fails in AltStore with a provisioning/App ID error mentioning entitlements | **Free team cannot provision `com.apple.developer.screen-recording`** — the known-risk outcome | This is a spike result, not a setup mistake. Screenshot the error; fallback is paid TestFlight (below) |
| "Untrusted Developer" on launch | Cert not trusted | Step 4.1 |
| "Developer Mode Required" | Developer Mode off | Step 4.2 |
| App crashes instantly on launch | Signing/entitlement mismatch, or stale AltServer | Update AltServer + AltStore to latest, reinstall; if it persists, send details |
| Picker never appears / Start does nothing | Entitlement stripped at re-sign, or capture permission denied | Check Settings → Privacy & Security for a screen-recording toggle for ShadowCast; note UI state text. Likely the stripped-entitlement outcome |
| Capture starts, error state shows missing entitlements (-3803) | Entitlement did not survive free-team signing | Definitive spike failure → paid route |
| Picker works, capture "starts", frame counter stays 0 | Stream started but no frames (background mode/consent issue) | Note fps/resolution fields and state text; try again staying in-app; report exact behavior |
| Frames flow in-app but stop when leaving | `screen-capture` background mode not honored | Note it — that's an M4 robustness item, not a signing failure |
| App stops opening after ~7 days | Signature expired | Refresh in AltStore with AltServer running on same Wi-Fi |

## What each outcome means

- **All checklist boxes pass:** free route works. ShadowCast lives on
  7-day refreshes via AltServer; no $99 needed. Proceed to M2
  (encode/mux/serve).
- **Install fails on provisioning, or capture dies with
  missing-entitlements:** the entitlement does not survive a free
  personal team — consistent with the Apple Forums report. No amount of
  AltStore/SideStore tweaking fixes an entitlement Apple won't put in a
  free profile. Fallback: **Apple Developer Program ($99/yr) +
  TestFlight**, where CI signs/uploads and entitlements provision
  properly. The code doesn't change; only the signing route does.
- **App installs and launches but picker/capture misbehaves in some
  other way:** send the exact state/error text before concluding
  anything — it may be a code bug, not a signing wall.

## Sources

- SideStore docs (install, pairing file, WireGuard, Developer Mode):
  https://nythepegasus.github.io/SideStore-Docs/guides/install.html
- Entitlement carry-over by tool (AltStore Classic 2.2+ keeps
  increased-memory-limit; SideStore 0.7 free ID does not; ad-hoc-sign
  trick so re-signers see entitlements):
  https://github.com/LNPANDY/NX2Apple/blob/main/ENTITLEMENTS.md
- Free-ID limits + entitlement stripping examples:
  https://github.com/saksham2001/pulseloopios/blob/HEAD/docs/getting-started/sideloading.md
- Personal Team provisioning failure for
  `com.apple.developer.screen-recording` (Apple Developer Forums,
  Nov 2026): https://developer.apple.com/forums/tags/screencapturekit
- AltStore Windows setup (Apple iTunes/iCloud, Wi-Fi sync, trust,
  Developer Mode): https://docs.champions-digital-game.com/start/ios/
