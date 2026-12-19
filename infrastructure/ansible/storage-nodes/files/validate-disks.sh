#!/usr/bin/env bash
# Read-only disk validation for Ceph OSD candidates.
# Never writes to any device: uses lsblk, blkid -p, findmnt, pvs/vgs/lvs, wipefs -n only.
#
# Usage: validate-disks.sh [--expected-size-gb N] [--tolerance-gb N] [--device PATH] [--quiet]
# Exit codes:
#   0  exactly one clean candidate (and it matches --device when given)
#   2  no clean candidate
#   3  more than one clean candidate (operator must choose with --device)
#   4  --device given but it is not a clean candidate
#   5  usage / environment error
# Last line is machine readable:
#   RESULT status=<ok|none|ambiguous|mismatch> device=<kname> by_id=<path> size_bytes=<n>

set -euo pipefail

EXPECTED_GB=150
TOLERANCE_GB=5
WANT_DEVICE=""
QUIET=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --expected-size-gb) EXPECTED_GB="$2"; shift 2 ;;
    --tolerance-gb)     TOLERANCE_GB="$2"; shift 2 ;;
    --device)           WANT_DEVICE="$2"; shift 2 ;;
    --quiet)            QUIET=1; shift ;;
    *) echo "unknown argument: $1" >&2; echo "RESULT status=error device= by_id= size_bytes=0"; exit 5 ;;
  esac
done

if [[ $EUID -ne 0 ]]; then
  echo "must run as root (blkid -p / wipefs -n need device read access)" >&2
  echo "RESULT status=error device= by_id= size_bytes=0"
  exit 5
fi

for bin in lsblk blkid findmnt wipefs; do
  command -v "$bin" >/dev/null || { echo "missing $bin" >&2; echo "RESULT status=error device= by_id= size_bytes=0"; exit 5; }
done

log() { [[ $QUIET -eq 1 ]] || echo "$@"; }

if [[ $QUIET -eq 0 ]]; then
  echo "=== lsblk ==="
  lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS,MODEL,SERIAL,ROTA
  echo "=== blkid ==="
  blkid || true
  echo "=== findmnt (real filesystems) ==="
  findmnt -rn -o TARGET,SOURCE,FSTYPE -t nosysfs,noproc,nodevtmpfs,notmpfs,nocgroup2,nooverlay || true
  if command -v pvs >/dev/null; then
    echo "=== pvs ==="; pvs 2>/dev/null || true
    echo "=== vgs ==="; vgs 2>/dev/null || true
    echo "=== lvs ==="; lvs 2>/dev/null || true
  else
    echo "=== lvm2 not installed: pvs/vgs/lvs skipped ==="
  fi
  echo
fi

# Disks backing / (follows LVM / dm / partitions down to the physical disk).
root_src=$(findmnt -no SOURCE /)
root_src=${root_src%%\[*}
mapfile -t root_disks < <(lsblk -nso NAME,TYPE "$root_src" 2>/dev/null | awk '$2=="disk"{gsub(/^[^[:alnum:]]+/,"",$1); print $1}')

lvm_pvs=""
if command -v pvs >/dev/null; then
  lvm_pvs=$(pvs --noheadings -o pv_name 2>/dev/null | awk '{print $1}' || true)
fi

min_bytes=$(( (EXPECTED_GB - TOLERANCE_GB) * 1000 * 1000 * 1000 ))
max_bytes=$(( (EXPECTED_GB + TOLERANCE_GB) * 1024 * 1024 * 1024 ))

stable_id() {
  local kname="$1" link best=""
  for prefix in wwn- scsi-3 scsi- ata- nvme-eui. nvme-; do
    for link in /dev/disk/by-id/${prefix}*; do
      [[ -e "$link" ]] || continue
      [[ "$link" == *-part* ]] && continue
      if [[ "$(readlink -f "$link")" == "/dev/$kname" ]]; then best="$link"; break 2; fi
    done
  done
  if [[ -z "$best" ]]; then
    for link in /dev/disk/by-path/*; do
      [[ -e "$link" ]] || continue
      [[ "$link" == *-part* ]] && continue
      if [[ "$(readlink -f "$link")" == "/dev/$kname" ]]; then best="$link"; break; fi
    done
  fi
  echo "$best"
}

want_kname=""
if [[ -n "$WANT_DEVICE" ]]; then
  if [[ ! -e "$WANT_DEVICE" ]]; then
    log "REJECT $WANT_DEVICE reason=device-path-not-found"
    echo "RESULT status=mismatch device= by_id=$WANT_DEVICE size_bytes=0"
    exit 4
  fi
  want_kname=$(basename "$(readlink -f "$WANT_DEVICE")")
fi

candidates=()
declare -A cand_id cand_size

while read -r kname type; do
  [[ "$type" == "disk" ]] || continue
  case "$kname" in loop*|sr*|rbd*|nbd*|zram*|ram*|fd*) continue ;; esac

  reasons=()
  dev="/dev/$kname"
  size=$(lsblk -bdn -o SIZE "$dev")

  for r in "${root_disks[@]}"; do [[ "$r" == "$kname" ]] && reasons+=("os-disk"); done
  (( size < min_bytes || size > max_bytes )) && reasons+=("size-${size}B-outside-${EXPECTED_GB}GB+-${TOLERANCE_GB}")
  (( $(lsblk -n -o NAME "$dev" | wc -l) > 1 )) && reasons+=("has-children(partitions/lvm/dm)")
  [[ -n "$(lsblk -dn -o FSTYPE "$dev" | tr -d '[:space:]')" ]] && reasons+=("fstype=$(lsblk -dn -o FSTYPE "$dev")")
  [[ -n "$(lsblk -n -o MOUNTPOINTS "$dev" | tr -d '[:space:]')" ]] && reasons+=("mounted")
  if blkid -p "$dev" >/dev/null 2>&1; then reasons+=("blkid-signature"); fi
  [[ -n "$(wipefs -n "$dev" 2>/dev/null)" ]] && reasons+=("wipefs-signature")
  if [[ -n "$lvm_pvs" ]] && grep -qx "$dev" <<<"$lvm_pvs"; then reasons+=("lvm-pv"); fi
  [[ -n "$(ls -A "/sys/block/$kname/holders" 2>/dev/null)" ]] && reasons+=("has-holders")
  [[ "$(cat "/sys/block/$kname/ro" 2>/dev/null || echo 0)" == "1" ]] && reasons+=("read-only")

  id=$(stable_id "$kname")
  [[ -z "$id" ]] && reasons+=("no-stable-by-id-path(check disk.EnableUUID=TRUE)")

  if (( ${#reasons[@]} > 0 )); then
    log "REJECT $dev size=${size} by_id=${id:-none} reason=$(IFS=,; echo "${reasons[*]}")"
  else
    log "CANDIDATE $dev size=${size} by_id=$id model=$(lsblk -dn -o MODEL "$dev" | xargs) serial=$(lsblk -dn -o SERIAL "$dev" | xargs) rota=$(lsblk -dn -o ROTA "$dev" | xargs)"
    candidates+=("$kname"); cand_id[$kname]="$id"; cand_size[$kname]="$size"
  fi
done < <(lsblk -dn -o KNAME,TYPE)

if [[ -n "$want_kname" ]]; then
  for c in "${candidates[@]}"; do
    if [[ "$c" == "$want_kname" ]]; then
      echo "RESULT status=ok device=$c by_id=${cand_id[$c]} size_bytes=${cand_size[$c]}"
      exit 0
    fi
  done
  echo "RESULT status=mismatch device=$want_kname by_id=$WANT_DEVICE size_bytes=0"
  exit 4
fi

case ${#candidates[@]} in
  0) echo "RESULT status=none device= by_id= size_bytes=0"; exit 2 ;;
  1) c="${candidates[0]}"; echo "RESULT status=ok device=$c by_id=${cand_id[$c]} size_bytes=${cand_size[$c]}"; exit 0 ;;
  *) echo "RESULT status=ambiguous device=$(IFS=,; echo "${candidates[*]}") by_id= size_bytes=0"; exit 3 ;;
esac
