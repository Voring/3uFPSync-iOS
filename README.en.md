# 3uFPSync-iOS

<p align="center">
  <img src="docs/icon.png" width="160" alt="3uFPSync-iOS">
</p>

English | [简体中文](README.md)

## What This App Does

- **Wireless pairing**: On iOS 27, you can pair directly from the phone itself, and the pairing code appears in the app and in the Dynamic Island; you can also import a remote pairing file generated on a computer.
- **Built-in loopback**: The app includes its own loopback tunnel, so you can reach local services without installing external apps such as LocalDevVPN or StikDebug (using an external loopback still works too).
- **3u authorization**: Tap install or "Re-authorize", and the app automatically syncs authorization with the 3u server and writes 3u's FairPlay authorization into this phone, so the phone recognizes the 3u-encrypted apps described below. If the device is already authorized, installing other 3u-encrypted IPAs automatically skips online authorization and installs directly using the device's existing authorization; if the device authorization becomes invalid, the app automatically re-authorizes and retries.
- **Open IPAs from other apps**: uses the system "Open In / Share to 3uFPSync-iOS" document type (the IPA UTI is `com.apple.itunes.ipa`, `LSSupportsOpeningDocumentsInPlace=false`); tapping 3uFPSync-iOS from Files, QQ, etc. opens the main app directly and imports/selects the IPA automatically, without a share extension or App Group.
- **One-tap LocalDevVPN install**: The app bundles a pre-processed LocalDevVPN installer; if LocalDevVPN is already installed on the phone, it is skipped automatically and not installed again.
- **Install encrypted IPAs downloaded with 3uTools**: On the "Install" page, choose an encrypted IPA downloaded with 3uTools, and the app processes and installs it automatically (provided the package's SINF can be opened with 3u/c1f2 credentials and its format is compatible; upstream has only tested the LocalDevVPN sample in practice, and other apps have not been individually verified). You can select multiple IPAs at once, previously imported IPAs are remembered, multiple selected IPAs can be installed together in a batch, and IPAs can also be imported by sharing from another app or opening with another app.
- **Tunnel status detection**: The top of the Install page shows whether a tunnel is currently available. Both the built-in loopback and external loopbacks such as LocalDevVPN count; it is not limited to the built-in loopback. Detection works in two steps: a control port (65432) that nobody listens on must answer RST, which proves packets really reflect onto this device; then the RemotePairing port is dialled, preferring the advertised Bonjour port since iOS may pick a new one after a reboot. A proxy VPN that swallows the SYN never answers RST, so it is not mistaken for a working loopback, and a working loopback with no service shows "Tunnel up · service not ready".
- **Multiple languages**: By default the app follows the system language. You can also manually choose 简体中文 / 繁體中文 / English / 日本語 / 한국어 / Español under "Settings → Language".

## Which IPAs Can Be Installed and Which Cannot

**Can be installed:**
- **Encrypted IPAs downloaded from 3uTools** (the package contains `SC_Info/*.sinf`, and `priv` can be opened with 3u's c1f2 credentials, with a SINF format compatible with the standard layout). Once selected, the app processes and installs it automatically.
- **Original App Store packages encrypted with another account's credential**: enter that account's 32-hex FairPlay credential in "Settings → Source Credential". The app first tries c1f2, falls back to the source credential to unwrap `priv`, then re-wraps with c1f2; the package must still be unmodified and have a compatible SINF layout.
- The bundled LocalDevVPN (already processed ahead of time, and also the sample verified upstream).

> Note: Upstream 3uFPSync only released and tested one re-personalized sample, LocalDevVPN, and has no general-purpose repackaging tool; we implemented automatic processing following the same method. Different apps may have different SINF versions and extension structures. If an incompatible package is encountered, the app reports the issue and refuses to install it, so we cannot guarantee that "every 3uTools package will always succeed."

**Cannot be installed:**
- An original encrypted IPA that you downloaded from the App Store with your own Apple ID — unless you enter that account's credential in "Settings → Source Credential", the app cannot open it and reports "This IPA's SINF is not encrypted with c1f2 credentials".
- An IPA that has already been decrypted and has no `SC_Info/*.sinf`.
- Apps that are too old or incompatible with this phone (they may install but fail to open).

**Why?** The key (keybag entry) written into the phone by 3u authorization corresponds to the c1f2 credentials. Only packages encrypted with c1f2 can be converted by the app into a format that matches this key; packages encrypted with another account's key do not have the original key and cannot be converted.

## About the Source Credential

- The source credential is an **Apple ID–level FairPlay account credential** (16 bytes, 32 hex characters); it is not a device UDID, a device key, or an Apple ID password.
- Any jailbroken device signed in to the **same Apple ID that downloaded the IPA** can be used to export a working credential; the app only uses the 32-hex value and does not care which device exported it.
- A credential exported from a device signed in to a different Apple ID cannot decrypt this IPA; the app reports "This IPA's SINF cannot be decrypted with the provided source credential (wrong credential or not the matching account's package)".
- It must be the **raw 16-byte credential** exported by the tool (32-hex, or `credential.bin` converted to hex); a device-bound encrypted blob, Apple ID password, or other key will not work.
- The credential is stored only in the local Keychain and is never uploaded.

## How to Use

1. Open 3uFPSync-iOS and complete pairing in "Settings" (on iOS 27, wireless pairing is recommended).
2. On the "Install" page, turn on "Built-in Loopback" (if you already use an external loopback app, you can use the external loopback directly).
3. To install LocalDevVPN, tap "Install LocalDevVPN"; to install other 3u-encrypted IPAs, tap "Choose IPA File" (multiple selection is supported, and you can also share IPAs in from other apps), check the IPAs you want in the imported list, and then tap "Install IPA"; multiple IPAs are installed one after another in a batch.
4. During installation you can follow the progress of each stage; if it fails, the specific reason is shown, and the log is available under "Settings → Install Log".

## Does the Authorization Stay Valid?

- Once written, the authorization is **not lost by an ordinary reboot, a system update, or uninstalling and reinstalling the app**.
- Only **erasing the phone, restoring it to factory settings, or restoring a system backup** clears the authorization; afterward, go to "Settings → Device Authorization → Re-authorize" and tap once.
- "Settings → Device Authorization" also shows the current authorization status and the time of the last authorization.

## Known Limitations

- Installation requires a **remote pairing record** (wireless pairing or an imported remote pairing file); a traditional lockdown pairing file can only be used to read information, not to complete installation.
- Encrypted IPAs whose `priv` can be opened with **c1f2 credentials or the source credential entered in Settings**, and whose SINF format is compatible, are supported. Regular packages downloaded from 3uTools fall into the first category; SINF versions/structures may differ between apps and have not been verified individually. Original packages without a matching source credential, already-decrypted packages, and packages with a special or unreadable SINF format do not work.
- The 3u service (`a2-s.3u.com`) must be available, and the device must already be authorized.
- The first time the built-in loopback is turned on, you must allow the VPN configuration in the system prompt; when re-signing the IPA, you must include the entitlements described below.
- If the built-in loopback VPN is running on the phone during installation, turn it off before installing the new app version.

## iOS 16.4 branch

The `ios16.4` branch lowers the minimum system requirement from iOS 17 to **iOS 16.4** with the same feature set, replacing only the iOS 17 system APIs:

- `deploymentTarget` and `IPHONEOS_DEPLOYMENT_TARGET` in `project.yml` are now `16.4` (all three targets).
- `.sensoryFeedback(_:trigger:)` (iOS 17) is re-implemented with UIKit feedback generators as `hapticFeedback(_:trigger:)` in `FPSync/Compatibility.swift`.
- `ContentUnavailableView` (iOS 17) is replaced by the equivalent `EmptyStateView`.
- `.smooth(duration:)` animations (iOS 17) become `.easeInOut(duration:)`.
- The two-parameter `.onChange(of:)` closure (iOS 17) becomes the single-parameter form; `.topBarTrailing` (iOS 17) becomes `.navigationBarTrailing`.
- The "Requirements" row now reads iOS 16.4.
- New Settings → Diagnostics → Tunnel diagnostics: probes the loopback control port, lockdown, the remote pairing port, 127.0.0.1 and the Bonjour advertisement, prints a verdict, and copies the whole thing in one tap.

The only behavioural difference:

- **Wireless self-pairing still requires iOS 27**, because that is an OS mechanism rather than an API choice. On iOS 16.4, generate a remote pairing file on a computer and import it under Settings → Pairing → Import pairing file.
- The Dynamic Island / Lock Screen PIN uses a Live Activity, supported since iOS 16.1, so it works on 16.4.
- The built-in loopback, 3u authorization, encrypted-IPA installation and signing requirements are identical to `main`; CI still produces an unsigned IPA.

## Signing Notes

CI builds an **unsigned** IPA. When re-signing, you must inject:

- Main app `FPSync.app`: `Support/FPSync.entitlements`
- Loopback extension `PlugIns/FPSyncTunnel.appex`: `Support/FPSyncTunnel.entitlements` (same Team ID / provisioning profile as the main app)

The built-in loopback requires the `com.apple.developer.networking.networkextension` (packet-tunnel-provider) and `com.apple.developer.networking.vpn.api` (allow-vpn) entitlements in the signature; if the signature lacks these entitlements, turn off the built-in loopback and use an external loopback instead. Opening IPAs from other apps uses the system document type (`com.apple.itunes.ipa`) and needs neither an App Group nor a share extension.

## Layout

- `FPSync/`: installation flow and UI
- `FPSync/IPA/`: SINF rewriting and ZIP rewriting inside IPAs
- `Shared/`: protocol and shared models
- `FPSyncTunnel/`: built-in loopback extension
- `FPSyncWidgets/`: Dynamic Island extension for the wireless pairing PIN
- `Tests/ProtocolTests/`, `Tests/IPATests/`: tests for the protocol and IPA processing
- `Resources/`: bundled `LocalDevVPN_1.3.0.c1f2.ipa`

## Building

GitHub Actions is pinned to Xcode 27. It runs the protocol tests and IPA tests first, then builds an unsigned IPA and uploads it as an artifact; no releases are published. The Xcode project is generated from `project.yml` by XcodeGen 2.49.1.

Underlying device communication uses the FFI from [jkcoxson/idevice](https://github.com/jkcoxson/idevice) (MIT); the SINF format references [fairplay-decrypt](https://github.com/EthanArbuckle/fairplay-decrypt) and [fairplay-scinfo](https://github.com/vnc0/fairplay-scinfo).

## Credits

Protocol research comes from [khanhduytran0/3uFPSync](https://github.com/khanhduytran0/3uFPSync) (MIT); the bundled LocalDevVPN IPA comes from that repository.

## License

MIT. See [LICENSE](LICENSE).
