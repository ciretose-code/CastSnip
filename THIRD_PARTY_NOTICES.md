# Third-party notices

CastSnip's own source is released under the MIT License (see [LICENSE](LICENSE)).
This file lists the third-party software CastSnip includes or links, and the
other material you should know about when you redistribute it.

> **Draft for maintainer review.** Items marked **TODO** need to be confirmed
> against the actual package contents before a release. This is a notice file,
> not legal advice.

## Software included in the app

### LAME (MP3 encoder)

- **Used for:** encoding the final mix to MP3 (`CastSnip/LameEncoder.swift`).
- **Source:** the LAME MP3 encoder, packaged for Swift Package Manager as
  <https://github.com/ciretose-code/LAME> (version 4.0.0 or later, a binary,
  arm64-only package; see `project.yml`).
- **License:** GNU Lesser General Public License (LGPL), version 2 or later.
  Upstream project: <https://lame.sourceforge.io/>.
- **Notice to ship:** LAME is copyright its authors (the LAME project). When you
  distribute CastSnip, include the LGPL text and this notice, and say that the
  app uses LAME. The Xcode project copies `README.md` into the app, but until
  this file is added to the app's resources (see `project.yml`) or placed next
  to the app in the DMG, a release does **not** carry this notice.
- **Your obligations as a distributor (summary):**
  - You may use LAME from a program under another license (CastSnip is MIT).
  - Recipients must be able to replace the LAME library with a modified
    version. Because the package is linked as a binary, keep the LAME source
    (or a written offer for it) available, and make sure the build can be
    relinked, or link it dynamically.
  - Don't forbid reverse engineering for the purpose of debugging such
    modifications.
- **TODO:** confirm the exact LAME version and license text bundled in
  `ciretose-code/LAME`, add its `COPYING`/`LICENSE` file to the app's
  acknowledgements, and decide how relinking is supported.
- **TODO (patents):** MP3 patents have expired, but check your own
  jurisdiction if you distribute commercially.

### Apple frameworks

`AutoEditKit` (the in-repo package under `Packages/AutoEditKit`) has no
third-party package dependencies. It uses system frameworks only: Foundation,
AVFoundation, Accelerate, CoreML, Speech, Vision, NaturalLanguage,
FoundationModels, CoreGraphics, CoreImage, ImageIO, CryptoKit, Compression,
Security, UniformTypeIdentifiers, os, AppKit and UIKit. These are part of the
operating system and are used under Apple's developer terms; nothing is
redistributed.

## Models and data bundled with the app

These are not third-party code, but they were derived from recordings and
transcripts that other people own or appear in.

| Item | What it is | Derived from |
| --- | --- | --- |
| `Models/pu-all23.autoeditmodel` | Filler / reaction detector (CoreML) | Audio of 23 *Mostly Security* episodes (the two hosts' voices) |
| `Packages/AutoEditKit/Sources/AutoEditChapters/Resources/chapter-model.json` | Chapter-start model | Transcripts and chapters of that show's episodes |
| `Packages/AutoEditKit/Sources/AutoEditTitles/Resources/title-ranker.json`, `title-style.json`, `title-word-df.json` | Title ranking, style and word statistics | Titles and transcripts of that show's episodes |

- The model files contain learned weights and statistics, not audio or
  transcripts. The word-frequency file stores hashed words, not text.
- **TODO:** confirm you have the hosts' and show owner's permission to
  distribute models trained on their recordings, and that releasing them under
  the project's MIT license is intended. If not, remove them from the
  repository. Only the filler detector can be swapped by users (Settings →
  Auto Edit installs another `.autoeditmodel`). The chapter and title
  resources are loaded from the `AutoEditKit` package and have no user-install
  path, so removing them also disables or changes the chapter and title
  suggestions that depend on them.
  **TODO:** decide what a build without them should do.
- The "house style" for chapter art is based on the show's logo. The logo
  (`Assets/CastSnipLogo.pxd` and any artwork derived from the show's branding)
  is **not** covered by the MIT License. Remove or replace it in forks.

## Optional online services

CastSnip talks to these only when you use the matching feature. They are not
bundled and no code from them is included.

- **Article pages and images (Chapter Art).** CastSnip downloads the pages your
  chapters and notes link to, to find candidate images. Those pages and images
  belong to their publishers. A candidate is a suggestion only: check you have
  the right to use an image before putting it in a published episode.
- **Google Gemini image generation** (optional, your own API key). Use is
  governed by the Gemini API terms: <https://ai.google.dev/gemini-api/terms>.
- **OpenAI image generation** (optional, your own API key). Use is governed by
  OpenAI's terms: <https://openai.com/policies/terms-of-use>.

You are responsible for complying with those terms and for how you use the
output. Keys you enter in Settings are stored in the macOS Keychain and are
never written to files or logs. The command-line tools instead read
`GEMINI_API_KEY` or `OPENAI_API_KEY` from the process environment (checked
before the Keychain); CastSnip doesn't store those, and keeping them out of
shell history and logs is up to you.
