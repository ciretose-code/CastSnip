# CastSnip

[![Release](https://img.shields.io/github/v/release/ciretose-code/CastSnip)](https://github.com/ciretose-code/CastSnip/releases/latest)
![macOS 26.6+](https://img.shields.io/badge/macOS-26.6%2B-blue)
![iPadOS 26+](https://img.shields.io/badge/iPadOS-26%2B-blue)
[![License](https://img.shields.io/github/license/ciretose-code/CastSnip)](LICENSE)

An open-source podcast editor and finisher for Mac and iPad, reimagined as a replacement for Ferrite and Forecast

## Editing host tracks

CastSnip also edits the two hosts' raw tracks before the metadata step.

- **Start:** drop both hosts' tracks on the start screen, or choose File → New Multitrack Edit… (⇧⌘N).
- **Edit:** Remove Silence mutes each track where it is quiet. Remove Fillers finds "um" and "uh" with a small on-device model. Tighten removes time only where both hosts are quiet. Auto Edit runs those three in order. False Starts, Repeats and Flagged Words add suggestions that start switched off.
- **Review:** every edit is in a list. Jump to it, play it against the original, switch it off or resize it.
- **Mix & Finish:** mixes the edit and opens it in the metadata window for titles, chapters and art. Encode to MP3 from there.
- **Suggestions:** chapter starts, chapter titles, an episode title and a summary, from a transcript made on this Mac and, if you attach them, the episode's notes. Chapter art comes from the linked articles.

### What leaves your Mac

Audio never does. Transcription, titles and the summary run on device; the summary needs Apple Intelligence. Chapter art fetches the pages your chapters and notes link to. Generating art with Gemini or OpenAI is optional and uses your own API key, kept in the Keychain.

### Tuned for one show

This was built for the Mostly Security podcast, and some of it is tuned to that show:

- The built-in filler model (`Models/pu-all23.autoeditmodel`) was trained on its two hosts and is untested on other voices. Install another from Settings → Auto Edit.
- The chapter and title models and the summary's style were trained on that show's episodes.
- The chapter art house style comes from its logo. Change it in Settings → Chapter Art.

Your own show's name, authors and file prefix go in Settings → Show. Nothing about a show is built in. For Debug builds you can preset them in `Configs/Local.xcconfig` (see `Local.xcconfig.example`); Release builds ignore that.

### Licenses and attribution

CastSnip's code is MIT licensed ([LICENSE](LICENSE)). It links the LAME MP3 encoder (LGPL) and otherwise uses only Apple frameworks; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for details. That file must accompany every release: it is bundled in the app and should also sit next to it in the DMG.

Two things are **not** covered by the MIT license or are worth checking before you redistribute:

- **Trained models.** The built-in filler, chapter and title models were trained on recordings and transcripts of the Mostly Security podcast. Make sure you have the right to share them, or install your own models instead.
- **Images.** Chapter art finds images on the articles you link, and AI generation uses your own Gemini or OpenAI account and is subject to their terms. You are responsible for having the right to use any image you publish. The show's logo and branding are not licensed for reuse.

## Building

### Maintainers

Open `CastSnip.xcodeproj` in Xcode and build as usual.

### Contributors (other Apple teams)

The checked-in `.xcodeproj` may be signed for a specific team. To build with your own team without fighting over team IDs in git:

1. Install [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`
2. Copy the local signing config and set your Team ID:
   ```bash
   cp Configs/Local.xcconfig.example Configs/Local.xcconfig
   # edit Configs/Local.xcconfig — set DEVELOPMENT_TEAM
   ```
3. Generate a local project: `xcodegen`
4. Open the generated `CastSnip.xcodeproj` and build.

Edit `project.yml` if you need a different bundle identifier or other project settings for your fork.

**Please do not commit** a regenerated `.xcodeproj` whose only change is your `DEVELOPMENT_TEAM`. Keep `Configs/Local.xcconfig` local (it is gitignored). Structural project changes should go through `project.yml` (or a maintainer updating the checked-in project) via pull request.

### iPad

`project.yml` also defines the iPad app, `CastSnip-iPad` (iPadOS 26, iPad only). It shares the `CastSnip/` sources with the Mac app: Mac-only code lives in `CastSnip/Platform/macOS/`, iPad-only code in `CastSnip/Platform/iOS/`, and the rest is shared.

- Signing: the committed default is team `6D39SX3E6V` and bundle ID `com.ciretose.podcast.CastSnipEditor`, which is what Xcode Cloud archives. Override `CASTSNIP_IPAD_TEAM` and `CASTSNIP_IPAD_BUNDLE_ID` in `Configs/Local.xcconfig` (see the example). The Mac target's signing doesn't change.
- Check both apps: `scripts/check-ipad.sh` runs the Mac tests, builds the iPad app and runs the shared tests on an iPad simulator.
- Install on an iPad (paired, unlocked, Developer Mode on): `DEVICE=<UDID> scripts/install-ipad.sh [--launch]`.

## Releasing

Maintainers cut a signed, notarized CastSnip DMG from `main` via the shared osxr toolkit (`osxr.json`). Use `/osxr:release` in Claude/Cursor, or run the toolkit script directly. Dry-run is the default; pass `--apply` only to notarize and publish.

One-time machine setup is `/osxr:setup` (Developer ID, `osxr-notary` keychain profile, minisign under `~/.config/osxr/`).

The shipped app is `CastSnip.app` inside a notarized DMG. In-app **Check for Updates…** (CastSnip menu and Settings → Updates) polls this repo’s GitHub Releases and opens the download page when a newer build is available.
