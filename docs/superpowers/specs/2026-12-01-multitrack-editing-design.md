# Multitrack editing: edit the hosts' raw tracks in CastSnip

**Date:** 2026-12-01  
**Status:** built in Jon's fork; proposed for this repo  
**Size:** large addition

## Intent

CastSnip handles the last step of an episode: chapters, artwork, ID3 tags and the MP3. The step before it, turning two hosts' raw tracks into one edited mix, was done by hand in Ferrite. This adds that step to CastSnip, so an episode goes from raw tracks to a tagged MP3 in one app.

## Goals

- Drop two raw tracks and get the routine edits done automatically: silence, fillers, long pauses.
- Keep the editor in charge. Every automatic edit can be heard, switched off or resized before mixing.
- Hand the mix to the existing metadata window with its chapters, and keep what was typed there when the edit is mixed again.
- Suggest, never decide: chapter starts, chapter titles, an episode title, a summary and chapter art are offered for one click or ignored.
- Run on the Mac. Audio is never uploaded.

## Non-goals

- A general audio editor. It is built for two hosts, one track each.
- Replacing the metadata window. Its chapter list, waveform, transport and save path are the same.
- An iPad version. That is separate work.

## Design

### Two workspaces in one window

The main window opens on a start screen: **Edit Host Tracks** on the left (drop two files) and **Edit Metadata** on the right (drop one file, as before). The multitrack editor replaces the start screen in the same window. File → New Multitrack Edit… (⇧⌘N) and Back to Multitrack Edit switch between them.

### The multitrack editor

- Two waveform lanes on the raw timeline, with every edit drawn on them.
- Edit passes add layers: Remove Silence, Remove Fillers, Tighten, False Starts, Repeats, Flagged Words. Auto Edit runs silence, fillers and tighten in order.
- The edit list on the right: jump to an edit, play it or the original, switch it off, resize it, or label it, with undo.
- Edits are saved and restored, so an episode can be closed and continued.
- Mix & Open writes the mix and opens it in the metadata window. Sidecar files next to the mix carry the chapters, the transcript and the notes.

### The libraries

The editing logic has no user interface and lives in a Swift package inside this repo, `Packages/AutoEditKit`, with four libraries and their tests:

| Library | Does |
|---|---|
| AutoEditKit | audio reading, silence, the filler features and model, tighten, false starts and repeats, flagged words, levels, render, transcription, episode notes |
| AutoEditChapters | chapter starts, chapter title options, the summary |
| AutoEditTitles | episode title suggestions |
| AutoEditChapterArt | finding, cropping and generating chapter art |

They use Apple frameworks only: no package dependencies, no Python and no helper processes.

### The filler model

Fillers are found by a small Core ML model, `Models/pu-all23.autoeditmodel` (1.9 MB). It ships in the app and is used by default. Another model can be installed from Settings → Auto Edit. The thresholds that go with a model are in its manifest, so a new model needs no code change.

### Settings

Three new tabs: **Show**, **Auto Edit** and **Chapter Art**. Show holds the show's name, authors, file prefix, artwork and MP3 format. Nothing about a particular show is committed: the defaults are "My Podcast", no authors and no prefix.

### Where things are kept

Everything the editor saves is under the app container's `Application Support/AutoEdit/`: mixes (pruned after 14 days), saved edits (`Reviews`), transcripts, chapter art, installed models, and labels of what was picked or rejected.

## What changes for existing users

- **Start screen.** The window opens on the two-sided start screen instead of the empty drop-in editor.
- **Inspector side.** The metadata inspector is on the right. It was on the left.
- **Encode format.** Encode to MP3 gains channel and sample-rate choices, and the show's default is 96 kbps mono 44.1 kHz. The default was 192 kbps.
- **Permissions.** The app declares speech recognition use, for on-device transcription. Entitlements are unchanged.

## Privacy and network

- Transcription, title suggestions and the summary run on device.
- Chapter art downloads the pages and images that the chapters and notes link to.
- Generating art with Gemini or OpenAI is optional, uses the user's own API key from the Keychain, and sends a text prompt only (the chapter's title and topic, the article's description and the style).
- The Flagged Words list stays in the app container and is never exported.

## Tuned for one show

The filler model was trained on two hosts' raw tracks from 23 episodes of Mostly Security and is untested on other voices. The chapter and title models, the summary's style examples and the chapter art house style also come from that show. Host names appear in a few word lists and in the summary prompt. Making those configurable is follow-up work.

## Testing

Unit tests cover the libraries (in the package) and the app (in `CastSnipTests`). The filler model, the chapter model and the title ranker were each measured on held-out episodes before they were adopted; those reports stay with the training code, outside this repo.

## Open for review

- Inspector on the right or back on the left.
- Whether the start screen should stay the first thing a user sees.
- Whether 96 kbps mono is the right default outside this show.
