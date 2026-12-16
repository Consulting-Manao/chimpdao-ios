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

The build folders are the cache: `chimp-tests-<configuration>` stays and builds incrementally, and
`scripts/test.sh` keeps only its last three result bundles. One simulator only: iPhone 17 Pro on the
newest runtime. `make prune` removes what Xcode never does: every other simulator that is not booted,
and DerivedData folders whose project is gone.

## Uploading a build

```bash
make testflight   # Chimp Test (Beta) to TestFlight
make appstore     # Chimp Mainnet, the build submitted for review
```

Each target checks a clean tree on `main`, runs `scripts/test.sh` and its ReleaseTests run, pushes `main` (Radicle,
`rad sync --announce`, then the GitHub mirror), archives into `~/Library/Developer/Xcode/Archives/<date>/` and uploads
with `scripts/ExportOptions.plist`. Run it; don't retype the steps.

- The build number is stamped at archive time (UTC `yyMMdd.HHmm`); never edit `CFBundleVersion`.
- `/usr/bin` comes first in `PATH` (the Makefile sets it): Homebrew's rsync makes the export fail with "Copy failed".
