# LoKoKeyboard

A soft fork of [LocalSend](https://github.com/localsend/localsend) for Android with a single screen: choose a reader,
type, send. It is for typing on a phone into KOReader on an e-ink reader, using the `lokokeyboard.koplugin` KOReader
plugin. The phone pairs with the plugin once by scanning a QR code, then connects to it directly; LocalSend's own
server and discovery do not run.

Licensed under Apache-2.0 like LocalSend, see [LICENSE](LICENSE).

## Differences from upstream

New code, which upstream merges do not touch:

- `app/lib/loko/`: the screens, their state, the client for the reader protocol and the startup
- `app/test/unit/loko/`, `app/test/widget/loko/`: tests, including a reader that runs in the test process
- `app/android/app/src/main/res/**/loko_icon*`: the icon
- `koplugin/`: the KOReader plugin that receives the text, its protocol and its tests
- `app/android/app/src/main/res/xml/loko_*_rules.xml`: backup exclusions

Changed upstream files, each marked with a "Modified for LoKoKeyboard" notice:

| File | Change |
| --- | --- |
| `app/lib/main.dart` | Starts on `LokoPage`; window title |
| `app/lib/provider/network/server/server_provider.dart` | Declines every incoming transfer |
| `packages/localsend_isolates/rust/src/api/discovery.rs` | Discovery stays on port 53317 whatever the HTTP port is |
| `app/android/app/build.gradle` | `applicationId`, debug signing fallback when `key.properties` is absent |
| `app/android/app/src/main/AndroidManifest.xml` | Name, icon, share intent filters commented out, camera permission, backup rules |
| `app/pubspec.yaml` | `mobile_scanner` for pairing codes |
| `app/android/app/src/debug/AndroidManifest.xml` | Name of debug builds |
| `app/android/app/src/main/kotlin/.../QuickTileService.kt` | Tile icon |

LocalSend's own screens stay in the code but nothing opens them.

The server provider still declines every incoming transfer, but nothing starts the server.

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

## Pairing on the phone

1. The reader menu at the top of the screen has **Pair a reader…**. It opens the camera. The first time, Android
   asks for camera access; if it was refused, the scanner says so and links to the app's settings. The camera is
   used only for the scanner.
2. After a valid code, the phone connects to the reader, checks that its certificate is the one in the code, and
   shows the 6-digit number. The reader shows the same number with Allow and Deny; the phone has no button but
   Cancel.
3. After Allow, the reader is added and chosen. **Manage readers** lists the paired readers. Removing one asks the
   reader to forget this phone. If the reader cannot be reached, the phone forgets it anyway and says that the
   reader still lists the phone until it is removed there too.

If the approval is interrupted (Cancel, leaving the page, the phone losing Wi-Fi, or 2 minutes without a decision),
nothing is stored on either side; scan a new code to try again. A spent or expired code says so.

Each send goes to the chosen reader's last known address. If that fails, the phone asks on the local network where
the reader is now, with a challenge only that reader can answer, and saves the new address only after a connection
to it proved the pinned certificate. A reader that answers `not_paired` is forgotten with a message; a reader that
is merely away stays paired.

Text longer than 4 KiB goes in pieces split between characters. All pieces must land in the same text field: if the
field closes or another one takes focus, sending stops, the text that did not arrive stays in the box, and nothing
is sent again by itself.

The phone's private key and the pairing secrets are kept in `FlutterSharedPreferences.xml`, which
`loko_data_extraction_rules.xml` (Android 12+) and `loko_backup_rules.xml` (older) exclude from cloud backups and
device transfers. After restoring or moving to a new phone, pair again.

Limits:

- Finding a moved reader needs a UDP broadcast on the same network. Networks with client isolation, and the Android
  emulator's virtual network, do not pass it; there the reader has to keep its address or be paired again.
- A reader with no phones left stops listening, so a phone it removed cannot be told: it reports the reader as
  unreachable and keeps it in its list until it is removed there too. With other phones still paired, the reader
  answers `not_paired` and the phone forgets it.
- The QR code carries an IPv4 address. Phone and reader must reach each other on the local network.
- `adb backup` of a debug build still contains `FlutterSharedPreferences.xml`: the rules cover cloud backups and
  device transfers, not adb backups of debuggable apps.
- Only Android is built and tested.

Earlier versions of the app sent text as a LocalSend file to localsend.koplugin with its text-input patch, and chose
the device from LocalSend discovery. That choice is not carried over: after
[moving off the old patch](#moving-off-the-old-patch), pair once.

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
   Add any new step there that network access depends on, such as a new permission.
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
