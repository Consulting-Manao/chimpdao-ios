# AGENTS.md

Guidance for people and AI assistants (Claude Code, Cursor) working in chimpdao-ios. Code comments and
commit messages are in French.

## Apps and bundle IDs

| Scheme | Configuration | Bundle ID | Network at first launch | Use |
|---|---|---|---|---|
| Chimp | Debug | `com.consulting-manao.chimp` (name "Chimp Dev") | testnet | development, design catalog |
| Chimp Admin | Admin | `com.consulting-manao.chimp.admin` | testnet | enrolment and admin tools |
| **Chimp Test** | Beta | `com.consulting-manao.chimp.test` | **mainnet** | **every TestFlight build** |
| Chimp Mainnet | Mainnet | `com.consulting-manao.chimp` | mainnet | **App Store submission only** |
| (Release) | Release | `com.consulting-manao.chimp` | testnet | the 2.2.0 app now on the App Store |

- **TestFlight is always Chimp Test** (`chimp.test`). Never upload a test build under the production
  ID `com.consulting-manao.chimp`: that record is the App Store app. Switch to the Chimp Mainnet scheme
  only to archive the build that is submitted for review, with the same `MARKETING_VERSION` as the
  Chimp Test builds that were tested.
- **The network is chosen in Settings › Network, in every app**, the App Store one included. The
  compiled network (`CHIMP_TESTNET`) is only the default at first launch. Do not make a build per
  network and do not gate the switch on a build flag.
- Both IDs are in `chimpdao.xyz/.well-known/apple-app-site-association` (passkeys); `chimp.admin` is
  deliberately not.

## Tests

`scripts/test.sh` is the one test command: scheme Chimp (Debug), one simulator, and a build folder kept
between runs, so only the first run is a full build. It must stay under 5 minutes. Use
`scripts/test.sh -only-testing:ChimpTests/<Suite>` for a targeted check. The optimized build
(`CHIMP_CONFIGURATION=ReleaseTests scripts/test.sh`) runs only before an archive. Never point a build at
a fresh `-derivedDataPath`, and do not run the same suite twice to "be sure".

## Uploading a build

```bash
PATH=/usr/bin:/bin:/usr/sbin:/sbin:$PATH xcodebuild -project Chimp.xcodeproj -scheme "Chimp Test" \
  -configuration Beta -destination 'generic/platform=iOS' -archivePath <path>.xcarchive \
  -allowProvisioningUpdates archive
PATH=/usr/bin:/bin:/usr/sbin:/sbin:$PATH xcodebuild -exportArchive -archivePath <path>.xcarchive \
  -exportOptionsPlist <options>.plist -exportPath <dir> -allowProvisioningUpdates
```

- Export options: `method` = `app-store-connect`, `destination` = `upload`, `signingStyle` = `automatic`,
  `teamID` = `PNT7K5H3H3`.
- The build number is stamped at archive time (UTC `yyMMdd.HHmm`); never edit `CFBundleVersion`.
- `/usr/bin` must come first in `PATH`: Homebrew's rsync makes the export fail with "Copy failed".
- Archive from a clean tree on `main`, after `scripts/test.sh` and its ReleaseTests run pass; push `main` to Radicle (`rad`, then
  `rad sync --announce`). GitHub (`origin`) is only a mirror.
