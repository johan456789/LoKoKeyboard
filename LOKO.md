# LoKoKeyboard

A soft fork of [LocalSend](https://github.com/localsend/localsend) for Android with a single screen: choose a device,
type, send. It is for typing on a phone into KOReader on an e-ink reader, using
[localsend.koplugin](https://github.com/johan456789/localsend.koplugin) with `patches/2-localsend-text-input.lua`.

Licensed under Apache-2.0 like LocalSend, see [LICENSE](LICENSE).

## Differences from upstream

New code, which upstream merges do not touch:

- `app/lib/loko/`: the screen, its state and its startup
- `app/test/widget/loko/`: tests
- `app/android/app/src/main/res/**/loko_icon*`: the icon
- `koplugin/`: the KOReader plugin that receives the text, its protocol and its tests

Changed upstream files, each marked with a "Modified for LoKoKeyboard" notice:

| File | Change |
| --- | --- |
| `app/lib/main.dart` | Starts on `LokoPage`; window title |
| `app/lib/provider/network/server/server_provider.dart` | Declines every incoming transfer |
| `packages/localsend_isolates/rust/src/api/discovery.rs` | Discovery stays on port 53317 whatever the HTTP port is |
| `app/android/app/build.gradle` | `applicationId`, debug signing fallback when `key.properties` is absent |
| `app/android/app/src/main/AndroidManifest.xml` | Name, icon, share intent filters commented out |
| `app/android/app/src/debug/AndroidManifest.xml` | Name of debug builds |
| `app/android/app/src/main/kotlin/.../QuickTileService.kt` | Tile icon |

LocalSend's own screens stay in the code but nothing opens them.

The HTTP server uses port 53318 so that LoKoKeyboard and LocalSend can run on the same phone.

The chosen device is remembered by its certificate fingerprint. Keep the koplugin's HTTPS setting on (the default):
with HTTPS off it takes a random fingerprint at every server start, so it has to be chosen again each time.

Discovery waits 2 seconds for a device to answer (LocalSend's default is 0.5), set in `app/lib/loko/loko_config.dart`.

The screen's few strings are English only.

Only Android is supported.

## KOReader plugin

`koplugin/lokokeyboard.koplugin` receives the text on the reader. It is a
standalone KOReader plugin: it does not need localsend.koplugin and does not
change it or any other plugin. [koplugin/PROTOCOL.md](koplugin/PROTOCOL.md)
describes pairing and the wire protocol.

### Install

Copy `koplugin/lokokeyboard.koplugin` into KOReader's `plugins/` folder (on a
Kindle, `koreader/plugins/`) and restart KOReader.

### Set up

1. On the reader, open **Tools › LoKoKeyboard › Pair a phone**. The reader
   shows a QR code that works once and expires after 2 minutes.
2. In LoKoKeyboard on the phone, tap **Pair a reader** and scan the code.
3. Both screens show the same 6-digit number. If they match, tap **Allow** on
   the reader; otherwise tap **Deny**.

Afterwards, whenever a text field is open on the reader, text sent from the
phone is inserted at the cursor. The same page lists the paired phones; tap
**Remove** to stop one from typing.

With no phone paired, opening a text field does nothing extra. With a paired
phone, the plugin listens on port 53319 only while a text field is open.
Password fields never receive text. Text never presses Enter.

### Moving off the old patch

The old setup used localsend.koplugin with
`patches/2-localsend-text-input.lua`. To switch:

1. Delete `koreader/patches/2-localsend-text-input.lua`. Leaving it installed
   would start a LocalSend receiver on every text field.
2. Install `lokokeyboard.koplugin` and restart KOReader.
3. Update LoKoKeyboard on the phone and pair once, as above.

localsend.koplugin can stay installed for file transfers; the two use
different ports and run side by side.

### Tests

The unit tests run with KOReader's own LuaJIT, from the KOReader directory:

```bash
./luajit <repo>/koplugin/spec/run.lua
```

The UI, the field tracking and the network were checked against KOReader
v2026.07.1 in its desktop emulator, with a test client that used the app's
kind of certificate. That run covered pairing, Deny, a spent code,
disconnects, field focus changes, password fields, a stalled client, a client
without a certificate, discovery, revocation, restart, and a file transfer
running at the same time. Token and approval expiry are covered by the unit tests.

## Releasing

Create tags such as `v1.19.1-loko.1` on `loko`. The base version must match
`app/pubspec.yaml`; use LoKoKeyboard release numbers 1 to 99 and increase the
number for each release so Android can install it over the previous one. The
workflow builds only the arm64 ABI; install `app-arm64-v8a-release.apk` on
current phones. Build jobs use the debug key when `key.properties` is absent;
the release job signs the APK with the `release` environment key. A manual run
started on a release tag also publishes a release; manual runs on branches only
build artifacts.

The inherited **Publish to WinGet** workflow is disabled in the fork's Actions
settings because it runs on every published release.

## Merging an upstream release

`main` mirrors upstream and `loko` is the fork.

```bash
git fetch upstream --tags
git switch -c merge/vX.Y.Z loko
git merge vX.Y.Z
```

After resolving conflicts, check:

1. `app/lib/loko/loko_init.dart` copies the parts of `postInit` (`app/lib/config/init.dart`) that sending needs.
   Add any new step there that sending or discovery depends on.
2. New upstream entry points (intent filters, services, notifications) must not open a LocalSend screen.
3. Use the Flutter version in `.fvmrc`, then run in `app/`:

```bash
fvm flutter pub get
fvm dart run build_runner build
fvm dart run slang
fvm flutter analyze
fvm flutter test
fvm flutter build apk --debug
```

Do not commit the generated files that these steps rewrite (`lib/gen/assets.gen.dart`, `test/mocks.mocks.dart`).
