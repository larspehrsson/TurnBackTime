# TurnBackTime

Backs up chosen folders on a Mac to a network drive and keeps earlier versions of every file.

There is a Mac app, and a command-line tool that does the same, apart from the schedule: that is set in the app.

> Keep another backup, such as Time Machine, running next to it until you trust it.

![The Recovery tab, with the files in the backup, how many versions there are of each, and deleted files](docs/recovery.png)

## The app

Get the DMG from [Releases](https://github.com/larspehrsson/TurnBackTime/releases/latest), open it, and drag TurnBackTime to
Applications. It works on Macs with macOS 14 or later, and updates itself: see TurnBackTime > Settings. An update waits until a
backup or restore is done, and only comes while the window is open.

In the Recovery tab, right-click a file to see its versions,
or double-click it for the full list. The size of a folder is what recovering it brings back, so deleted files in it don't count.
With a program such as Kaleidoscope, Beyond Compare or FileMerge, you can compare a version with the file as it is now. Choose which one in the settings.

![All versions of one file, with when each was changed and backed up](docs/versions.png)

Backups can run every few hours, once or twice a day, weekly or monthly. Set that with "Schedule…" on the Backup tab. Several
computers that use the same drive are best given different times. macOS then starts TurnBackTime in the background every five minutes, to see whether something is due. A time that was missed,
because the Mac was asleep or the network drive wasn't there, is made up for as soon as possible. macOS lists it in
System Settings under Login Items & Extensions, where it can be switched off. Keep the app in the Applications folder:
if it is moved or deleted, the schedule stops until the app is opened again.

![The Backup tab, with what is backed up, when, and where to](docs/backup.png)

The Log tab has a line for every backup. Click one to see what it did.

![The Log tab, with one of the backups opened](docs/log.png)

You get a notification when something needs your attention, and otherwise hear nothing:

- There was no complete backup on the drive for 3 days, whatever the reason: the drive is away, it keeps failing, or nobody
  started it. This comes once a day until it is solved. With a weekly or monthly schedule, only after one was missed.
- A scheduled backup failed, also after trying again.
- A scheduled backup couldn't read something that it could read before. In the Log, "Leave These Out…" leaves out what macOS doesn't let
  it read.
- Another computer in the same backup hasn't made one for a week.

Change this under "Remind me" in "Schedule…". For this, macOS starts TurnBackTime every five minutes without a schedule too. The
Backup tab says so when notifications or the background are turned off in System Settings.

### Without the network drive

When the drive isn't there, backups go on: what is new is kept on this Mac, compressed and encrypted as it will be on
the drive. After the drive is back, it is copied within five minutes if the backup has a schedule, and otherwise within a
minute while the app is open. For that, TurnBackTime needs a login for the network drive; without one, connect to it in
Finder. Until then it protects against mistakes, but not against losing this Mac.

- Versions made without the drive can be restored without it. The list of versions shows which ones are on this Mac, and
  which are on the drive.
- At most 10 GB is used, and 10% of the disk always stays free. Files that don't fit wait for the drive. To change that
  or turn it off, use "Connection…" on the Backup tab.
- Unchanged parts of large files are kept here as well, to make their new versions complete. That takes at most half of the
  limit; after that, such a version can only be restored with the drive.
- The first backup needs the drive. So do `cleanup` and `verify`.
- If another Mac changed the backup in the meantime, the versions made here are added to it.

### Several computers

Computers can share one backup. A file that they have in common is then stored once, also when it has another name or
is in another folder. On the second Mac, choose File > Use Existing Backup, and "Network Drive" to log
in to the drive that it is on. Then choose "Add this Mac", and its folders. "Replace" is for a new Mac that takes the place
of an old one, with its folders and versions; the old one can't back up there any more.

- Each computer has its own folders, exclusions, schedule and cleanup rules, and its own files in the Recovery tab. The
  menu "Computer" there shows the files of the others. Those can only be recovered to a folder that you choose.
- **All computers use the same password, and anyone who has it can read the files of all of them.** Their file names are also in
  the catalog on each Mac. For people who shouldn't see each other's files, make separate backups.
- They take turns: only one can write at a time. A schedule tries again after five minutes. If a Mac disappears in the
  middle, for example because it sleeps, another one takes over after 15 minutes, and the first continues later.
- "Delete This Mac's Files" leaves the files of the others alone. Whoever leaves last deletes the backup.
- Every computer needs a version of TurnBackTime that can share. Older ones refuse a shared backup.

### In Finder

Right-click a file or folder in Finder and look under Services, at the end of the menu:

- **Restore with TurnBackTime…** shows the versions of a file. For a folder it shows what is in the backup, including
  files that have been deleted since.
- **Back Up Now with TurnBackTime** starts the backup that includes it.

If it isn't in a backup, both offer to include it from then on. For a file, that is the folder that it is in.

They appear after the app has been opened once. To give them a keyboard shortcut or switch them off, go to System
Settings > Keyboard > Keyboard Shortcuts > Services > Files and Folders.

When choosing folders, Shift-Command-Period shows or hides hidden folders, as in Finder. That only changes what you
see: in a ticked folder, hidden folders are backed up either way. To leave one out, untick it.

## The command-line tool

The app contains it, in `TurnBackTime.app/Contents/Helpers/turnback`. Put a link to it in your PATH:

```sh
ln -s /Applications/TurnBackTime.app/Contents/Helpers/turnback /usr/local/bin/

turnback init MacBook --to /Volumes/storage --source ~/Documents --source ~/code
turnback backup --dry-run                      # see what would happen
turnback backup
```

Connect the network drive in Finder first. After `turnback login`, or with a login saved in the app, TurnBackTime
connects to it by itself from then on. macOS connects to a shared folder as one user at a time, so if you connect in
Finder as somebody else, TurnBackTime works as that user too, until you eject the drive. Give the app, or your terminal,
**Full Disk Access** (System Settings > Privacy & Security), or macOS hides some folders from the backup.

| Command            | What it does                                                                                                                                                                               |
| ------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `backup`           | Back up everything that changed. `--dry-run` only shows what would happen                                                                                                                  |
| `list <folder>`    | Show a folder in the backup, including deleted files                                                                                                                                       |
| `versions <file>`  | Show every version of a file                                                                                                                                                               |
| `restore <path>`   | Restore to where it was, or with `--to <folder>` somewhere else                                                                                                                            |
| `verify`           | Read the backup and check it. `--sample 5` checks a random 5%                                                                                                                              |
| `cleanup`          | Delete versions that are too old and free their space. `--dry-run` works here too                                                                                                          |
| `purge <path>`     | Delete a file or folder that is no longer on this Mac from the backup too, with every version of it                                                                                        |
| `status`           | Show backups and when they last ran                                                                                                                                                        |
| `connect <folder>` | Use an existing backup on this Mac: `--add --source <folder>` as one more computer, `--replace <name>` in place of one. When it is damaged, `--salvage` goes on without what can't be read |
| `password`         | Change the password of the backup                                                                                                                                                          |
| `login`            | Save the user name and password of the network drive                                                                                                                                       |
| `rebuild`          | Load this Mac's catalog again from the share                                                                                                                                               |
| `unlock`           | Remove a lock another Mac left behind. Only needed at once; after 15 minutes it no longer counts                                                                                           |
| `delete <name>`    | Delete a backup with every version in it, or only this Mac's files if others use it too (`--all-computers` deletes theirs as well). `--keep-data` only makes this Mac forget it            |

Restoring an older state: `restore <file> --version 123`, or `restore <folder> --at "2026-12-23 14:30"`.
Existing files are left alone unless you add `--overwrite`. `list`, `versions` and `restore` show the files of another
computer in the same backup with `--computer <name>`.

## Settings

`turnback status` shows where the settings file is. Edit it with any text editor.

- `sources`: folders to back up. Removing one treats its files as deleted; they're kept for `keepDeletedDays`.
- `excludedPaths`: files and folders inside the sources to leave out, as full paths.
- `exclude`: patterns with `.gitignore` rules, relative to each source. Case matters. In the app, "Add Developer Folders"
  adds the usual ones for Visual Studio, Go, Swift, Node and Python, such as `obj`, `bin/Debug` and `.venv`. Other folders called `bin`
  or `debug` stay in the backup.
- `skipRegenerable`: leave out `node_modules`, `vendor`, `target`, `build` and the like, but only when a
  project file such as `package.json` or `Cargo.toml` shows they can be recreated.
- `followLinks`: also back up what symbolic links point to. The link stays a link, and what it points to is backed up
  in its own place. Not followed: links to a folder they are in themselves, to network drives, to parts of macOS, and to
  anything you leave out.
- `schedule`: when it runs by itself. Better changed in the app, which also tells macOS.
- `remindDays`: after how many days without a complete backup you get a reminder. 0 is never.
- `watchOthers`: whether to say so when another computer in this backup hasn't made one for a week.
- `offline`, `offlineLimit`: whether to back up to this Mac while the drive isn't there, and how many GB that may use.
- `share`: the network drive to connect to. Its password is in the Keychain, not here.
- `keepVersions`, `keepDays`: an old version is deleted only when there are `keepVersions` newer or equal
  ones **and** it was replaced more than `keepDays` days ago.
- `keepDeletedDays`: how long deleted files are kept. 0 is forever.

Nothing is ever deleted from the backup except by `cleanup`, `purge` and `delete`, which only run when you run them. In the
app, `purge` is **Delete from Backup…**, when you right-click something deleted in the Recovery tab.

## Good to know

- **Encryption** is on unless you turn it off when creating a backup. The key is kept in the Keychain of this Mac.
  **On any other Mac you need the password. It can't be reset**, so keep it somewhere that isn't this Mac.
- Someone with access to the share can still see how large the backup is, how it grows, and roughly how large the
  stored pieces are. They can also delete it: encryption protects against reading, not against removal.
- The catalog on this Mac isn't encrypted by TurnBackTime. FileVault takes care of that.
- Network drives with a recycle bin keep empty leftovers of deleted data files at most.
- A new version means new _contents_. If only dates, permissions or tags change, the current version is updated.
- Something that can't be read, or a source that isn't connected, is never treated as deleted.
- Files that are only in iCloud are skipped, and counted in the output.
- Files are read while in use. A database or virtual machine that is running may be saved mid-change;
  you get a warning if a file changed during the backup.
- Hard links are restored as separate files.
- Data that `verify` finds damaged is reported, but not repaired.

## Ideas for later

- `verify` could repair damage from files that are still on the Mac.
- `cleanup` could run on a schedule.

## Development

`swift test --parallel` runs the tests. With `TURNBACK_HOME` set to a folder, settings and keys are kept there
instead of in your own Library and Keychain, which is useful for trying things out. `TURNBACK_TEST_SHARE` makes the tests use a folder on a real network drive. [FORMAT.md](FORMAT.md) describes the files on the share.

`scripts/build-app.sh` makes `build/TurnBackTime.app`, and `scripts/make-icon.sh` the icon from `Resources/AppIcon.svg`.

### Releases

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

## License

[MIT](LICENSE). The app contains [Sparkle](https://github.com/sparkle-project/Sparkle) (MIT), [Zstandard](https://github.com/facebook/zstd)
(BSD) and [Swift Argument Parser](https://github.com/apple/swift-argument-parser) (Apache 2.0). Their licenses are in
`Contents/Resources/Licenses` in the app.
