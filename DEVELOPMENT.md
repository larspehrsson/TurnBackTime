# Development

`swift test --parallel` runs the tests. With `TURNBACK_HOME` set to a folder, settings and keys are kept there
instead of in your own Library and Keychain, which is useful for trying things out. `TURNBACK_TEST_SHARE` makes the tests use a folder on a real network drive. [FORMAT.md](FORMAT.md) describes the files on the share.

`scripts/build-app.sh` makes `build/TurnBackTime.app`, and `scripts/make-icon.sh` the icon from `Resources/AppIcon.svg`.

## Releases

GitHub tests every push and pull request (`.github/workflows/build.yml`), and builds the app for Apple and Intel Macs:

- **A push to `main`** replaces the files of the [latest release](https://github.com/larspehrsson/TurnBackTime/releases/tag/latest), as
  version `0.2.<run number>`. **Installed copies update to it**, so what isn't ready belongs in a branch. Only changes to
  documentation don't make a release.
- **A tag** such as `v1.0.0` makes a release of its own, which stays, and which [Homebrew](#homebrew) installs from then on. Installed
  copies don't look at those.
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

`TAP_DEPLOY_KEY` is only for [Homebrew](#homebrew). Without it, a tag still makes a release, but Homebrew stays at the old one.

The update key is also in the login keychain of the Mac that made it, under the account `turnbacktime`. **Don't lose it**: installed copies
only accept updates signed with it (`SUPublicEDKey` in `scripts/build-app.sh`). To save a copy elsewhere:

```sh
.build/artifacts/sparkle/Sparkle/bin/generate_keys --account turnbacktime -x turnbacktime-update.key
```

### Homebrew

The cask is `Casks/turnbacktime.rb` in [homebrew-tap](https://github.com/larspehrsson/homebrew-tap). It installs the tagged releases,
because every push to `main` replaces the files of the latest one. To give Homebrew a new version:

1. Push `main`. If the first or second number of the version changes, change `BASE_VERSION` in `build.yml` too.
2. Then push the tag: `git tag v0.2.0 && git push origin v0.2.0`. After `main`, so that its build number is the higher one. Otherwise
   the app offers the build of `main` as an update right after installing.

`update-tap.yml` then sets the version and checksum in the cask. It never goes back to an older version, and ignores tags such as
`v1.0.0-beta`. To run it again: `gh workflow run update-tap.yml -f tag=v0.2.0`.

There's no need for a tag for every change: a copy from Homebrew updates itself from `main`, like all others.

It uses a deploy key that can only write to the tap. To replace it, delete the old one under the tap's Settings > Deploy keys, then:

```sh
ssh-keygen -t ed25519 -N "" -C "turnbacktime CI" -f tap-key
gh repo deploy-key add tap-key.pub -R larspehrsson/homebrew-tap --allow-write --title "turnbacktime CI"
gh secret set TAP_DEPLOY_KEY -R larspehrsson/TurnBackTime < tap-key
rm tap-key tap-key.pub
```
