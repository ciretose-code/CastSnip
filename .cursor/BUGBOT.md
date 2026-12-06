# Bugbot

Review each pull request for bugs that would ship. Leave an inline comment on every finding, with what fails and a concrete fix. Also post the review summary as a pull request comment.

## Flag

- Behavior bugs, broken state, and regressions in editing, import, playback, and export.
- A change that adds `CastSnipUITests` to the default scheme or `CastSnip.xctestplan`. The default plan runs `CastSnipTests` only.
- A new `CastSnipTests` file that is not part of the Xcode project the scheme builds.
- Xcode noise checked in as if it were a product change: scheme version rewrites, empty `CommandLineArguments`, `runPostActionsOnFailure`, `onlyGenerateCoverageForSpecifiedTargets`, and file-type bookkeeping on `LICENSE` or product references. `project.yml` is the source of truth for the generated project.
- The name `ciretose` written with any capital letter. It is always lowercase.

## Leave alone

- Style, naming, and formatting that do not change behavior.
- Local Xcode scheme rewrites that `project.yml` does not control.
