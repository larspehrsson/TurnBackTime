# Development

`swift test --parallel` runs the tests. With `TURNBACK_HOME` set to a folder, settings and keys are kept there
instead of in your own Library and Keychain, which is useful for trying things out. `TURNBACK_TEST_SHARE` makes the tests use a folder on a real network drive. [FORMAT.md](FORMAT.md) describes the files on the share.

`scripts/build-app.sh` makes `build/TurnBackTime.app`, and `scripts/make-icon.sh` the icon from `Resources/AppIcon.svg`.

## Releases

GitHub tests every push and pull request (`.github/workflows/build.yml`), and builds the app for Apple and Intel Macs:

- **A push to `main`** replaces the files of the [latest release](https://github.com/larspehrsson/TurnBackTime/releases/tag/latest), as
  version `0.1.<run number>`. **Installed copies update to it**, so what isn't ready belongs in a branch. Only changes to
  documentation don't make a release.
- **A tag** such as `v1.0.0` makes a release of its own, which stays. Installed copies don't look at those.
- **A pull request** publishes nothing. The app is attached to the run, without a certificate. To try a branch with the
  certificate: `gh workflow run build.yml --ref <branch>`.

Everything but pull requests is built on Lars's Mac, by a GitHub Actions runner in `/Users/ghrunner/actions-runner-turnbacktime`, because
GitHub's own Macs can keep a build waiting for hours. It runs as `ghrunner`, a hidden user that never logs in and can't read anyone's
files. While that Mac is off or asleep, builds wait. Pull requests are built on GitHub's machines, and none runs without approval
(Settings > Actions > General > _Require approval for all external contributors_). **Keep it that way**: a pull request can change where
it is built. To build everything on GitHub's machines again, set `runs-on: xcode-27` in the workflow.

If a test fails, or Apple doesn't notarize the app, nothing is published. The same if one of these secrets is missing:

| Secret                                                       | What it is                                                                         |
| ------------------------------------------------------------ | ---------------------------------------------------------------------------------- |
| `APPLE_CERTIFICATE`, `APPLE_CERTIFICATE_PASSWORD`            | The Developer ID certificate with its key, as base64 of a .p12 file                |
| `APPLE_API_KEY`, `APPLE_API_ISSUER`, `APPLE_API_PRIVATE_KEY` | A key from App Store Connect, for notarizing: its id, the issuer, and the .p8 file |
| `SPARKLE_PRIVATE_KEY`                                        | Signs updates, for [Sparkle](https://sparkle-project.org)                          |

The update key is also in the login keychain of the Mac that made it, under the account `turnbacktime`. **Don't lose it**: installed copies
only accept updates signed with it (`SUPublicEDKey` in `scripts/build-app.sh`). To save a copy elsewhere:

```sh
.build/artifacts/sparkle/Sparkle/bin/generate_keys --account turnbacktime -x turnbacktime-update.key
```
