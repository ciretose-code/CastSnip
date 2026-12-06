# Bugbot

Review each pull request for bugs that would ship. Leave an inline comment on every finding, with what fails and a concrete fix. Also post the review summary as a pull request comment.

## Flag

- Behavior bugs, broken state, and regressions in editing, import, playback, and export.
- A change that adds `CastSnipUITests` to the default scheme or `CastSnip.xctestplan`. The default plan runs `CastSnipTests` only.
- A new `CastSnipTests` file that is not part of the Xcode project the scheme builds.
- A checked-in diff that is only Xcode-on-open noise: scheme version, empty `CommandLineArguments`, `runPostActionsOnFailure`, `onlyGenerateCoverageForSpecifiedTargets`, or file-type bookkeeping on `LICENSE` or product references. Ask for that hunk to be dropped.
- The name `ciretose` written with any capital letter. It is always lowercase.

## Leave alone

- Style, naming, and formatting that do not change behavior.
- A `project.yml` change whose only purpose is to encode scheme version, empty `CommandLineArguments`, `runPostActionsOnFailure`, or `onlyGenerateCoverageForSpecifiedTargets`. `project.yml` does not control those fields, so do not ask for one.
