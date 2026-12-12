#!/bin/bash
# Forensic recovery test.
#
# For each file system, builds a small raw disk image, writes files whose
# content and names carry unique marker strings, shreds them with the real
# tool, then searches every byte of the raw image for the markers, the way a
# forensic examiner searches unallocated space. A decoy file that is NOT
# shredded must still be found, which proves the search works.
#
# This proves erasure at the file-system layer. It can't show what a flash
# chip keeps in cells the operating system can't address; THREAT_MODEL.md
# explains that limit.
#
# Usage: scripts/forensic-test.sh [file systems...]   (default: HFS+ ExFAT FAT32 APFS)
# Needs no admin rights.

set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN=${SHREDDER_BIN:-$ROOT/.build/debug/shredder}
SCAN="$ROOT/scripts/forensic_scan.py"
if [ ! -x "$BIN" ]; then
  echo "Build first: swift build" >&2
  exit 2
fi

WORK=$(mktemp -d /private/tmp/shredder-forensic.XXXXXX)
# Devices are recorded in a file: attach_raw runs in a subshell, so an array
# wouldn't reach the cleanup handler.
ATTACHED="$WORK/attached"
: >"$ATTACHED"

cleanup() {
  while read -r dev; do
    [ -n "$dev" ] && diskutil eject "$dev" >/dev/null 2>&1
  done <"$ATTACHED"
  rm -rf "$WORK"
}
trap cleanup EXIT

attach_raw() { # image -> /dev/diskN (not mounted)
  local dev
  dev=$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -nomount "$1" 2>/dev/null |
    awk '/^\/dev\/disk/{print $1; exit}')
  echo "$dev" >>"$ATTACHED"
  echo "$dev"
}

detach() {
  diskutil eject "$1" >/dev/null 2>&1 || hdiutil detach -force "$1" >/dev/null 2>&1
}

volume_device() { # fs dev -> device holding the mountable volume
  if [ "$1" = "APFS" ]; then
    local container
    container=$(diskutil info -plist "$2" | plutil -extract APFSContainerReference raw - 2>/dev/null)
    diskutil list -plist "$container" | plutil -extract AllDisksAndPartitions.0.APFSVolumes.0.DeviceIdentifier raw -
  else
    echo "$2"
  fi
}

format() { # fs dev
  case $1 in
    HFS+) newfs_hfs -J -v SHRED "$2" ;;
    ExFAT) newfs_exfat -v SHRED "$2" ;;
    FAT32) newfs_msdos -F 32 -c 1 -v SHRED "$2" ;;
    APFS) newfs_apfs -v SHRED "$2" ;;
  esac >/dev/null 2>&1
  sleep 1
}

mount_image() { # fs image mountpoint -> dev
  local dev vol
  dev=$(attach_raw "$2")
  vol=$(volume_device "$1" "$dev")
  mkdir -p "$3"
  diskutil mount -mountPoint "$3" "$vol" >/dev/null 2>&1 || { echo "mount failed" >&2; return 1; }
  echo "$dev"
}

scan() { # image markers-json
  python3 -I "$SCAN" "$1" "$2"
}

json_get() { python3 -I -c "import json,sys; print(json.loads(sys.argv[1])[sys.argv[2]])" "$1" "$2"; }

FAILED=0
RESULTS=()

# Modes:
#   shred      per-file shred only. exFAT/FAT must reach 0. HFS+ and APFS keep
#              file names in their journal / copy-on-write metadata (reported,
#              not a failure: the tool rates those Weak until wipe-free runs).
#   wipe-free  shred --then-wipe-free. Every file system must reach 0.
run_case() {
  local fs=$1 mode=$2
  local image="$WORK/$fs-$mode.img" mnt="$WORK/mnt-$fs-$mode"
  local content="SHREDTEST-CONTENT-$(uuidgen)"
  # 12 characters: exFAT splits names into 15-character pieces, and the
  # marker must sit inside one piece to be searchable.
  local name="zq$(uuidgen | tr -d - | tr 'A-Z' 'a-z' | cut -c1-10)"
  local decoy="SHREDTEST-DECOY-$(uuidgen)"
  local markers
  markers=$(printf '{"content":"%s","name":"%s","decoy":"%s"}' "$content" "$name" "$decoy")

  mkfile -n 64m "$image"
  local dev
  dev=$(attach_raw "$image")
  format "$fs" "$dev"
  detach "$dev"

  dev=$(mount_image "$fs" "$image" "$mnt") || { RESULTS+=("$fs: couldn't mount"); FAILED=1; return; }
  mkdir -p "$mnt/case/nested"
  yes "$content" | head -c 1048576 >"$mnt/case/$name.txt"
  echo "$content" >"$mnt/case/nested/$name-small.txt"
  yes "$decoy" | head -c 65536 >"$mnt/decoy.txt"
  sync
  detach "$dev"

  local before after
  before=$(scan "$image" "$markers")

  dev=$(mount_image "$fs" "$image" "$mnt") || { RESULTS+=("$fs: couldn't remount"); FAILED=1; return; }
  local extra=()
  [ "$mode" = "wipe-free" ] && extra=(--then-wipe-free)
  if ! "$BIN" shred --yes --hide-names ${extra[@]+"${extra[@]}"} "$mnt/case" >"$WORK/$fs-$mode.log" 2>&1; then
    echo "--- shredder output ($fs, $mode) ---"
    cat "$WORK/$fs-$mode.log"
  fi
  local leftover
  leftover=$(ls -A "$mnt" | grep -v -e '^decoy.txt$' -e '^\.' | tr '\n' ' ')
  sync
  detach "$dev"
  after=$(scan "$image" "$markers")

  local cb nb ca na da
  cb=$(json_get "$before" content); nb=$(json_get "$before" name)
  ca=$(json_get "$after" content); na=$(json_get "$after" name); da=$(json_get "$after" decoy)

  local verdict="PASS"
  if [ "$cb" -eq 0 ] || [ "$nb" -eq 0 ] || [ "$da" -eq 0 ]; then
    verdict="INVALID (markers not found before shredding, or decoy missing)"
    FAILED=1
  elif [ "$ca" -gt 0 ]; then
    verdict="FAIL (content survived)"
    FAILED=1
  elif [ "$na" -gt 0 ]; then
    if [ "$mode" = "shred" ] && { [ "$fs" = "APFS" ] || [ "$fs" = "HFS+" ]; }; then
      verdict="NAMES REMAIN (expected; rated Weak until wipe-free)"
    else
      verdict="FAIL (file names survived)"
      FAILED=1
    fi
  fi
  [ -n "$leftover" ] && { verdict="$verdict; items left on volume: $leftover"; FAILED=1; }
  RESULTS+=("$(printf '%-6s %-10s content %6s -> %-3s name %3s -> %-3s decoy %5s  %s' \
    "$fs" "$mode" "$cb" "$ca" "$nb" "$na" "$da" "$verdict")")
}

# Whole-drive wipe of a disk image holding a marked file.
run_drive_case() {
  local image="$WORK/drive.img" content="SHREDTEST-DRIVE-$(uuidgen)" dev mnt
  mkfile -n 64m "$image"
  dev=$(attach_raw "$image")
  diskutil eraseDisk ExFAT DRIVETEST GPT "$dev" >/dev/null 2>&1
  for slice in s1 s2; do
    mnt=$(diskutil info -plist "${dev}${slice}" 2>/dev/null | plutil -extract MountPoint raw - 2>/dev/null)
    [ -n "$mnt" ] && break
  done
  if [ -z "$mnt" ]; then RESULTS+=("drive: couldn't mount test drive"); FAILED=1; detach "$dev"; return; fi
  yes "$content" | head -c 2097152 >"$mnt/data.txt"
  sync
  local before after name
  name=${dev#/dev/}
  if ! "$BIN" wipe-drive "$name" --allow-disk-image --verify full --confirm "$name" >"$WORK/drive.log" 2>&1; then
    echo "--- shredder output (drive) ---"; cat "$WORK/drive.log"
  fi
  detach "$dev"
  after=$(scan "$image" "{\"content\":\"$content\"}")
  local ca verdict="PASS"
  ca=$(json_get "$after" content)
  grep -q "Read-back check (full): passed" "$WORK/drive.log" || { verdict="FAIL (read-back check)"; FAILED=1; }
  [ "$ca" -gt 0 ] && { verdict="FAIL (content survived)"; FAILED=1; }
  RESULTS+=("$(printf '%-6s %-10s content     ? -> %-3s %s' "drive" "wipe-drive" "$ca" "$verdict")")
}

# Shredding a folder must never touch another volume mounted inside it.
run_mount_crossing_case() {
  local host="$WORK/host.img" inner="$WORK/inner.img" hmnt="$WORK/mnt-host" hdev idev
  mkfile -n 32m "$host"; mkfile -n 32m "$inner"
  hdev=$(attach_raw "$host"); newfs_hfs -J -v HOST "$hdev" >/dev/null 2>&1
  mkdir -p "$hmnt"; diskutil mount -mountPoint "$hmnt" "$hdev" >/dev/null 2>&1
  mkdir -p "$hmnt/case/inner"
  echo "host file" >"$hmnt/case/host.txt"
  idev=$(attach_raw "$inner"); newfs_exfat -v INNER "$idev" >/dev/null 2>&1
  diskutil mount -mountPoint "$hmnt/case/inner" "$idev" >/dev/null 2>&1
  echo "must survive" >"$hmnt/case/inner/keep.txt"
  "$BIN" shred --yes --hide-names "$hmnt/case" >"$WORK/crossing.log" 2>&1
  local verdict="PASS"
  [ "$(cat "$hmnt/case/inner/keep.txt" 2>/dev/null)" = "must survive" ] || { verdict="FAIL (inner volume was touched)"; FAILED=1; }
  [ -e "$hmnt/case/host.txt" ] && { verdict="FAIL (host file not shredded)"; FAILED=1; }
  RESULTS+=("$(printf '%-6s %-10s %s' "mount" "crossing" "$verdict: a volume mounted inside the folder was left alone")")
  diskutil unmount "$hmnt/case/inner" >/dev/null 2>&1
  detach "$idev"; detach "$hdev"
}

FILESYSTEMS=("$@")
[ ${#FILESYSTEMS[@]} -eq 0 ] && FILESYSTEMS=(HFS+ ExFAT FAT32 APFS)
for fs in "${FILESYSTEMS[@]}"; do
  for mode in shred wipe-free; do
    echo "Testing $fs ($mode)..."
    run_case "$fs" "$mode"
  done
done
if [ $# -eq 0 ]; then
  echo "Testing whole-drive wipe..."
  run_drive_case
  echo "Testing mount crossing..."
  run_mount_crossing_case
fi

echo
echo "Marker hits on the raw disk (before shredding -> after shredding):"
for line in "${RESULTS[@]}"; do echo "  $line"; done
echo
if [ $FAILED -eq 0 ]; then
  echo "Forensic test passed."
else
  echo "Forensic test FAILED."
fi
exit $FAILED
