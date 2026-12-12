# Shredder

Shredder deletes files, and whole drives, so they can't be recovered. It also tells you honestly how sure that is.

Most "secure delete" tools overwrite a file several times and call it done. On a modern Mac that guarantees nothing. SSDs, USB sticks and APFS never write over old data in place: new data goes to new cells, and the old cells stay readable until the drive decides otherwise. Apple removed `srm` and "Secure Empty Trash" for this reason.

Shredder works out what kind of storage each item is on, uses the method that actually works there, and rates every result on one of three levels:

| Level | Meaning |
|---|---|
| **Certain** | Recovery would require breaking AES-256, breaking Apple's hardware encryption, or reassembling destroyed chips. |
| **Strong** | Recovery would need lab-grade work, or your password plus chip-level access to the drive. |
| **Weak** | Leftovers may be recoverable with forensic tools. Shredder tells you what would raise the level. |

It never says Certain unless the conditions for it are met.

## Using the app

The app has two buttons:
- **Delete Files:** drop files or folders on it and click **Delete Permanently**. The app picks the right method for each drive and quietly removes traces macOS kept of those files: thumbnails, download records, and Terminal and browser history. If anything is left, such as a copy in Time Machine or old pieces on a hard disk, the result screen says so in one sentence, with a **Fix** button where the app can fix it.
- **Wipe a Drive:** choose an external drive, decide whether it should come back encrypted or work with Windows too, and confirm. You'll be asked for your Mac password.

Encrypted containers, trace cleanup and the health check are in the **More** menu.

## What it does

- **Shred files and folders.** On your Mac's internal SSD it deletes and removes saved versions; overwriting there is pointless. On hard disks it overwrites in place and reads the data back to check. Before anything is touched, it looks for other copies: APFS snapshots, Time Machine backups and cloud folders.
- **Wipe free space** on external drives. This removes leftovers of earlier deletions, and old file names that HFS+ and APFS keep in their journal and metadata.
- **Wipe a whole external drive.** Encrypted volumes are deleted first, which destroys their keys. Then every block is overwritten and checked, and the drive can be reformatted as encrypted APFS.
- **Encrypted containers.** Files live in an AES-256 disk image whose random key exists only on your Mac. Destroying the container is Certain on any drive, USB sticks included. The catch: if your Mac is lost or erased, its containers can't be opened.
- **Trace cleanup.** Clears QuickLook thumbnails, recent-items lists, the download history macOS keeps, the clipboard, the Trash (shredded), and Mac debris on external drives. Opt-in modules handle browser and Terminal history (only entries naming your files), autosaved copies, and, with admin rights, the file activity log, the Spotlight index and the system log.
- **Health check.** Shows whether FileVault, your external drives and your Time Machine disk are encrypted. Encryption is what makes every later deletion safe.

### When 100% is possible, and when it isn't

**100% is possible:**
- Crypto-erase of a drive that was encrypted from its first use: a destroyed container, or Erase All Content and Settings for the Mac itself.
- The deleted contents of a file on an Apple silicon or T2 Mac's internal SSD with FileVault on, once no other copy exists.
- Physical destruction.

**Not possible from software:**
- Single files on unencrypted flash (USB sticks, SD cards, external SSDs): the drive keeps spare cells software can't reach.
- "No trace anywhere": cloud servers, other devices, email and backups are out of reach.

[docs/THREAT_MODEL.md](docs/THREAT_MODEL.md) explains the details and shows the test evidence.

## Install

1. Download `Shredder-x.y.z.zip` and `SHA256SUMS` from the Releases page. Check the zip: run `shasum -a 256 Shredder-x.y.z.zip` and compare the result with the line in `SHA256SUMS`.
2. Unzip it and move **Shredder.app** to Applications.
3. The app is open source and signed ad hoc, not with an Apple Developer ID, so macOS warns the first time you open it:
   - Open it once. When macOS refuses, go to **System Settings > Privacy & Security** and click **Open Anyway**. On macOS 15 and later, right-click > Open no longer works for this.
   - Alternatively, run `xattr -dr com.apple.quarantine /Applications/Shredder.app` in Terminal.
4. For trace cleanup, give it **Full Disk Access**: System Settings > Privacy & Security > Full Disk Access, add Shredder. Each new version has a new ad hoc signature, so grant it again after updating.

Steps that change the whole system, such as wiping a drive or purging snapshots, ask for an administrator password through the standard macOS dialog.

### Command-line tool

The same engine is available as `shredder`. It is in the release (`shredder`, signed ad hoc) and inside the app at `Shredder.app/Contents/Helpers/shredder`.

```sh
shredder inspect ~/Documents/old-taxes          # where it lives, how it would be shredded, how sure
shredder shred --from-stdin                     # paste paths, one per line (keeps names out of shell history)
shredder shred --then-wipe-free /Volumes/USB/x  # shred, then wipe that drive's free space
shredder copies ~/Documents/old-taxes           # snapshots, Time Machine and cloud copies
shredder container create Private --in /Volumes/USB --size 10g
shredder container move-in Private ~/Documents/old-taxes
shredder container destroy Private              # Certain on any drive (sudo also purges key snapshots)
shredder drives                                 # external drives and whether they can be wiped
sudo shredder wipe-drive disk4 --format apfs-encrypted
shredder traces scan                            # what macOS remembers; changes nothing
shredder encrypt-check
```

Run `shredder help` for every option. Preview with `--dry-run` before anything destructive.

## Safety

Shredder is built to destroy data, so these rules are enforced in code:
- **What it can touch:** only items in your home folder, on other volumes, and in temporary folders. System locations, your home folder itself, the folders macOS needs (Desktop, Library…), your keychains and its own key store are refused.
- **Links and other volumes:** it never follows symlinks, and never walks into another volume mounted inside a folder.
- **Hard links:** files with other hard links are left alone unless you say otherwise, because overwriting would destroy the data under every name.
- **Items that change:** an item that changed after the preview is skipped.
- **Whole-drive wipes:** only external drives. The drive is identified by serial number, size and port as well as its "diskN" name, and re-checked before every destructive step. You must type its name, and mounting is blocked while it is written.
- **Admin steps:** these go through a job file the root process verifies. Paths never reach a shell.

## Build from source

Needs macOS 13 or later and the Swift 6 toolchain: Xcode, or just the Command Line Tools. There are no third-party dependencies.

```sh
swift build                 # debug build: .build/debug/shredder and .build/debug/ShredderApp
scripts/test.sh             # unit tests (Swift Testing)
scripts/forensic-test.sh    # forensic recovery test on disk images (no admin rights needed)
scripts/build-app.sh        # universal Shredder.app, signed ad hoc, zip and checksums in dist/
```

The forensic test builds small raw disk images in HFS+, exFAT, FAT32 and APFS. It writes files whose contents and names carry unique markers, shreds them with the real tool, then searches every byte of the raw image for the markers, the way an examiner searches free space. A decoy file that isn't shredded must still be found, which proves the search works.

## License

[MIT](LICENSE). Shredder destroys data on purpose and for good. Use it at your own risk, and check the target before you confirm.
