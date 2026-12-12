# Threat model and limits

This document explains what Shredder can and can't guarantee, and why. It is written for people who want to check the claims rather than take them on trust.

## Who it protects against

| Adversary | What they have | What protects you |
|---|---|---|
| **Finder** | Your drive or Mac, but not your password (lost, stolen, sold, sent for repair) | Encryption. With FileVault and encrypted external drives, everything is ciphertext, deleted or not. |
| **Examiner** | Your unlocked Mac or your password, plus standard forensic tools | Proper deletion: no other copies (snapshots, backups, versions, cloud), free space overwritten where that reaches the data, traces reduced. |
| **Lab** | All of the above, plus chip-level access (removing flash chips, drive firmware) | Only crypto-erase of data that was always encrypted, or physical destruction. |

Shredder's levels are defined against the strongest of these:

- **Certain**: no known method recovers the data, short of breaking AES-256 or Apple's hardware encryption, or reassembling destroyed chips.
- **Strong**: recovery needs lab-grade work, or your password plus chip-level access.
- **Weak**: an examiner with forensic tools may recover leftovers.

## Why overwriting isn't enough

- **Flash memory** (SSDs, USB sticks, SD cards) never overwrites in place. Its controller writes new data to fresh cells, maps the old address to them, and keeps the old cells, including a reserve the operating system can't address, until it erases them on its own schedule. A UCSD study (Wei et al., FAST 2011) found that every single-file overwrite method it tested failed on SSDs, and that some drives' built-in erase commands were implemented incorrectly.
- **APFS** is copy-on-write. Its metadata, including file names, is always written to new blocks, and data blocks shared with clones or snapshots are never overwritten.
- **HFS+** journals metadata, so file names are copied into the journal.

This is why Apple removed `srm` and Secure Empty Trash, and why Shredder doesn't offer multi-pass overwriting on SSDs. One random pass is all a hard disk needs (NIST SP 800-88); extra passes add time, not safety.

## What each method achieves

### Your Mac's internal SSD (Apple silicon or T2, FileVault on): Certain once no other copy exists

The storage is encrypted in hardware with keys bound to the chip. Deleted blocks are trimmed, and forensic tools can only copy the files the system still lists: they can't carve deleted data out of free space. So the deleted contents themselves are out of reach. What leaks in practice are **copies**:
- local APFS snapshots
- Time Machine backups
- saved document versions
- iCloud and other cloud folders
- clones

Shredder removes saved versions automatically. It reports every other copy it finds and won't say Certain while any remain. Single files can't be removed from Time Machine backups; only whole backups can be deleted.

Overwriting is skipped here: it can't reach the original cells and only wears the drive.

### Hard disks

Overwriting reaches the original sectors on exFAT, FAT and HFS+, but file names remain in places a per-file shred can't reach:

| File system | Per-file shred | After a free-space wipe |
|---|---|---|
| exFAT, FAT | Contents and names gone (names are overwritten in place by same-length renames) | Same |
| HFS+ | Contents gone; names remain in the journal, so rated **Weak** | Turning the journal off and on moves it and frees the old one, then the fill overwrites it: **Strong** |
| APFS | Copy-on-write leaves old copies of data and names, so rated **Weak** | Free space filled, then many entries created and kept, forcing APFS to reuse old metadata blocks: **Strong** |

Hard disks never reach Certain from software. Sectors the drive retired as bad keep their old data, and only the drive's firmware can reach them. Physical destruction is the only 100% option.

### External flash (USB sticks, SD cards, external SSDs)

Shredding a single file on unencrypted flash is rated **Weak**, and no software can do better: spare cells keep old data. What works instead:
- **Encrypted containers:** Certain on destroy.
- **A whole-drive wipe:** two passes over every addressable block plus TRIM. This is the NIST "Clear" level, rated **Strong**; spare cells remain.
- **Physical destruction** of a drive that ever held unencrypted data: the only 100% option.

If you can't tell whether a drive is flash or a spinning disk, Shredder treats it as flash so it never overclaims.

### Encrypted containers: Certain on destroy

A container is an AES-256 disk image whose key is 32 random bytes stored only in `~/Library/Application Support/Shredder/keys`. That folder is excluded from Time Machine and Spotlight before any key is written.

There is no password, so there is nothing to guess or force out of you. Destroying a container does four things:
1. deletes the key from the internal SSD, where deletion is Certain on Apple silicon or T2 Macs with FileVault;
2. purges local snapshots that may hold the key (needs admin rights);
3. lowers the level if the key folder was not excluded from Time Machine;
4. deletes the image.

Every copy of the image, wherever it went, is then ciphertext without a key. Tests confirm that a copy of the image taken before destroy can't be opened afterwards.

**Costs:**
- If the Mac is lost or erased, its containers can't be opened.
- While a container is open, anyone using your logged-in Mac can read it.

### Whole-drive wipe

The wipe runs in this order:
1. Confirm the drive by serial number, size and port.
2. Delete encrypted APFS volumes (crypto-erase).
3. Replace the partition map with empty space, so no file system can write back during the wipe.
4. Block mounting.
5. Overwrite every block (1 pass for hard disks, 2 for flash).
6. Read back samples, or everything.
7. TRIM, then optionally reformat as encrypted APFS.

The drive is re-checked before every destructive step. It rates **Certain** only if you confirm every volume was encrypted from the drive's first use; that rating assumes the drive password was strong and private.

## Traces

Shredder reduces traces; it can't promise to remove them everywhere. macOS and apps record file activity in places no tool fully knows, and the list changes with each release. Covered: QuickLook thumbnails, recent-items lists, the download (quarantine) database, the clipboard, the Trash, external-drive debris (`._` files, `.DS_Store`, Spotlight index, activity log), browser and Terminal history, autosaved copies, the file activity log, the Spotlight index and the system log.

Out of reach:
- cloud servers and other synced devices
- backups that aren't connected
- email and chat copies
- caches of apps Shredder doesn't know
- the memory of a running, unlocked Mac

Shredder tries not to leave traces of its own:
- The app and CLI write no logs with file names.
- Reports stay in memory.
- The CLI offers `--from-stdin`, and warns that a typed command line lands in shell history.

## Evidence

`scripts/forensic-test.sh` runs these checks on raw disk images:

| File system | Per-file shred (hits: contents, names) | Shred + free-space wipe |
|---|---|---|
| HFS+ | 0, names remain (expected) | 0, 0 |
| exFAT | 0, 0 | 0, 0 |
| FAT32 | 0, 0 | 0, 0 |
| APFS | 0, names remain (expected) | 0, 0 |
| Whole-drive wipe | | 0 |
| Mount crossing | A volume mounted inside the shredded folder is left untouched | |

These tests prove erasure at the file-system layer, meaning what software on the Mac can read. They can't show what a flash chip keeps in cells the operating system can't address. For flash, the guarantees above rest on encryption, not on overwriting.

Building these tests changed the design: the first runs showed that renames add copies of names on HFS+ and APFS, and that APFS only releases freed blocks after a few transactions.
