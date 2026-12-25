# Format of a backup, versions 1 and 2

Version 2 is the same as 1, but with more than one computer in it. A program that doesn't know about that must not write to it.

```
MacBook.turnbacktime/
  repository.json   format version, id, and for an encrypted backup its locked key
  settings.json     copy of the settings, for a new Mac (encrypted if the backup is)
  catalog           SQLite database, compressed with zstd; refreshed about once a day
  data-0001 ...     everything else, about 1 GB each
  lock              only while a computer is writing, see below
```

Numbers are little-endian. Checksums called CRC are CRC-32 as in zip.

## Data files

A 32-byte header: `TBDATA01`, repository id (16 bytes), file number (u32), CRC of the 28 bytes before it.
After that come records, only ever added at the end:

| Bytes | Record header (64 bytes) |
|---|---|
| 0-3 | `TBR1` |
| 4 | Type: 1 object, 2 list, 3 commit |
| 5 | Compression: 0 none, 1 zstd |
| 8-15 | Stored length: how many bytes follow the header |
| 16-23 | Original length |
| 24-55 | SHA-256 of the original contents, or a keyed hash if encrypted |
| 60-63 | CRC of bytes 0-59 |

- **Object**: up to 4 MB of a file, or the extended attributes and access list of a file, as JSON.
  Identical objects are stored once.
- **List**: what was added to the catalog, one JSON object per line. An object that was damaged can be stored again. A later list
  then has it with the same id and another place, and the last one counts.
- **Commit**: JSON with a sequence number, where its lists are and where the previous commit is.
  If `full` is true, its lists hold the entire catalog and nothing earlier is needed.
  `listHashes` and `previousHash` say what is in those places: the hash from the header of each record, in hex. Without them,
  an older list of the same backup could be put in the place of another. They are missing in what versions before 0.1.34 wrote,
  and those versions ignore them.

Right after each commit comes a 64-byte **trailer**: `TBTRAIL1`, repository id, sequence (i64), offset of the
commit record (i64), its own offset (i64), 12 zero bytes, CRC of the 60 bytes before it.

**Anything after the last valid trailer is unfinished work** and is removed by the next backup.

## Encryption

A random 256-bit master key does the work. `repository.json` holds it, locked with AES-256-GCM (additional data:
the repository id) by a key made from the password: PBKDF2-HMAC-SHA256 with the salt and number of iterations next
to it, password in Unicode NFC. Changing the password only replaces this lock.

HKDF-SHA256 (salt: repository id) makes three keys from the master key, named by their info text:

- `turnbacktime records`: contents of records, AES-256-GCM, stored as nonce (12), data, tag (16). Compression comes first.
  Additional data: repository id, type (1 byte), compression (1 byte), original length (i64), hash.
- `turnbacktime names`: the hash in a record header is HMAC-SHA256 with this key. A plain checksum would show which
  known files are in the backup.
- `turnbacktime files`: `settings.json` as one piece, with the repository id and `settings` as additional data. The
  `catalog` is `TBFILE01`, a random id (16), then pieces of 4 MB plus 28 bytes, each with the repository id, `catalog`,
  random id, piece number (i64) and whether it is the last (1 byte) as additional data.

Not hidden: record headers and trailers, so the number, kind and size of records.

## Order of writing

1. Objects and lists go to the share, then the commit and trailer, then a flush to disk.
2. Only then does the catalog on the Mac move to the new state. If the Mac stops in between, it
   catches up from the share next time.
3. Long backups commit every 1 GB or 5 minutes.
4. Cleanup copies what is still needed to new files, reads the copies back, writes a full list, and
   deletes the old files last.

## Several computers

The table `computers` has the name, settings and top folder (`root`) of each. For the first that is node 0, which has no row;
for others a node with parent -1. `runs.computer` says who made a run, and through `versions.created_run` whose a version is.
A new computer gets a number that no computer had before, also not one that is gone: higher than every other one, and than the
`sequence` of the newest commit.
Objects belong to nobody: they stay as long as a version of any computer uses them.

`lock` is JSON: `machine`, `host`, `since`, `token` (random) and `beat`, a number that goes up every minute while its owner is at work.
`hardware`, a SHA-256 of the hardware UUID and `machine` in hex, tells a Mac from one that was made from a copy of its disk.
A lock that is 15 minutes older than a file written just now can be taken over, also when it can't be read, or when it is 15 minutes
newer, because the clock of the drive was wrong: rename it, check that it is still the same
one, and create a new one. Its owner may only be asleep, so whoever takes over leaves the unfinished work alone and begins a new
data file. Right before a computer writes to a data file or deletes one, it checks that the lock still has its own token, and stops if
not. Should it commit anyway, in that moment, the last commit in the data file with the highest number counts, and a computer that
finds its own last commit isn't an ancestor of that one loads the catalog again. After a commit it checks once more, because if that
one doesn't count, what it was to replace is still needed: the old files after a cleanup, or what was waiting on the computer itself.
If it does count, nobody needs those any more, so they are deleted without checking again.
A network drive may keep the old lock for as long as its owner has the file open, so it gets another name (`lock.old-…`, and then
`lock.old-….tmp` when it is deleted) and stays until a later computer can delete it.

Until there is a commit in the new data file, the next computer has to stay away from the old one too. So a takeover that saved nothing
doesn't delete its lock, and `turnback unlock` doesn't either. They write in it that nobody has it: an empty `machine`, a new `token`, and
a date long ago, so that anyone can take it over at once. After a crash, `tookOver` in the lock tells its owner the same. And whoever
creates a lock and finds a `lock.old-…` without `.tmp` at the end was just quicker than the one who took over, and does as if it did that itself.

## Getting files out without TurnBackTime

This is for a backup without encryption. For an encrypted one, decrypt the catalog and pieces first, as described above.

```sh
zstd -d catalog -o catalog.sqlite
sqlite3 catalog.sqlite "SELECT o.file, o.offset, o.stored, o.raw FROM nodes n
  JOIN versions v ON v.node = n.id JOIN chunks c ON c.version = v.id
  JOIN objects o ON o.id = c.object WHERE n.name = 'letter.txt' ORDER BY v.id, c.seq"
```

Each row is a piece of the file: skip `offset + 64` bytes into `data-<file>` and take `stored` bytes. If `stored`
is less than `raw`, decompress it with `zstd -d`. Put the pieces after each other. `nodes` holds the folder tree
(`parent` is 0 at the top, or the `root` of a computer); a version is current when `ended_run` is empty.
