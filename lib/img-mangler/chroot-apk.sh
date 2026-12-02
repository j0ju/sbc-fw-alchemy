#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
#
# chroot-apk ROOT APK-ARGS...
#   drop-in for `chroot ROOT apk APK-ARGS...`
#
# Works around a qemu-user limitation when building foreign arch images:
# apk restores modes with fchmodat(..., AT_SYMLINK_NOFOLLOW), musl maps that
# to fchmodat2 (syscall 452). qemu-user (<= 10.0 at least) returns ENOSYS,
# musl then falls back to /proc/self/fd/N, which does not exist in a chroot
# during `docker build`. Result: setuid/setgid bits are lost, apk warns
#   WARNING: <pkg>: failed to preserve <path>: permission
# and exits with the number of affected packages.
#
# If ALL errors of the run are such "permission" warnings, re-apply owner and
# mode from ROOT/lib/apk/db/installed natively (outside the chroot), clear the
# packages' "broken files" flag (f:f) in the db, so later apk runs do not keep
# failing, and succeed. Any other error is passed through unchanged.

set -eu

[ $# -ge 2 ] || {
  echo "usage: ${0##*/} ROOT APK-ARGS..." >&2
  exit 2
}

root="${1%/}"
shift

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

{ rc=0
  chroot "$root" apk "$@" 2>&1 || rc=$?
  echo "$rc" > "$tmp/rc"
} | tee "$tmp/log"
rc="$(cat "$tmp/rc")"

[ "$rc" != 0 ] || exit 0

# strip possible ANSI colors
sed 's/\x1b\[[0-9;]*m//g' "$tmp/log" > "$tmp/plain"

# the error summary is missing with -q, rc is the error count anyway
errors="$(sed -n 's/^\([0-9][0-9]*\) errors\{0,1\};.*/\1/p' "$tmp/plain" | tail -n 1)"
sed -n 's/^WARNING: \(.*\): failed to preserve \(.*\): permission$/\1 \2/p' "$tmp/plain" | sort -u > "$tmp/lost"
npaths="$(wc -l < "$tmp/lost")"
npaths="${npaths##* }"
cut -d' ' -f2- "$tmp/lost" > "$tmp/paths"
cut -d' ' -f1 "$tmp/lost" | sort -u > "$tmp/pkgs"
# apk counts one error per broken package, not per file
npkgs="$(wc -l < "$tmp/pkgs")"
npkgs="${npkgs##* }"
# any other warning or error: do not touch anything
nother="$(grep -E '^(WARNING|ERROR):' "$tmp/plain" | grep -cv ': failed to preserve .*: permission$' || :)"

if [ "$npkgs" != "$rc" ] || [ "${errors:-$rc}" != "$rc" ] || [ "$nother" != 0 ]; then
  echo "${0##*/}: apk failed with $rc error(s), not (only) lost permissions - not fixing up" >&2
  exit "$rc"
fi

echo "${0##*/}: apk could not set $npaths file mode(s) in $npkgs package(s) (qemu-user lacks fchmodat2), re-applying from apk db"

# emit "path uid gid mode" for the requested paths from the installed db
awk -v list="$tmp/paths" '
  BEGIN { while ((getline p < list) > 0) want[p] = 1 }
  /^F:/ { dir = substr($0, 3); file = ""; next }
  /^R:/ { file = substr($0, 3); next }
  /^a:/ && file != "" {
    path = (dir == "" ? file : dir "/" file)
    if (path in want) {
      split(substr($0, 3), a, ":")
      print path, a[1], a[2], a[3]
      delete want[path]
    }
    file = ""
  }
  END { for (p in want) { print "missing " p > "/dev/stderr"; bad = 1 }; exit bad }
' "$root/lib/apk/db/installed" > "$tmp/fix" || {
  echo "${0##*/}: could not find all paths in $root/lib/apk/db/installed" >&2
  exit "$rc"
}

while read -r path uid gid mode; do
  f="$root/$path"
  # chown first: it clears setuid/setgid bits
  chown "$uid:$gid" "$f"
  chmod "$mode" "$f"
  have="$(stat -c %a "$f")"
  if [ "$have" != "${mode#0}" ]; then
    echo "${0##*/}: failed to set mode $mode on /$path (is $have)" >&2
    exit "$rc"
  fi
  echo " * /$path $uid:$gid $mode"
done < "$tmp/fix"

# clear "broken files" flag of the fixed packages, keep other flags
db="$root/lib/apk/db/installed"
awk -v list="$tmp/pkgs" '
  BEGIN { while ((getline p < list) > 0) fixed[p] = 1 }
  /^P:/ { name = substr($0, 3) }
  /^V:/ { ver = substr($0, 3) }
  /^$/  { name = ver = "" }
  /^f:/ && ((name "-" ver) in fixed) {
    flags = substr($0, 3)
    gsub("f", "", flags)
    if (flags == "") next
    $0 = "f:" flags
  }
  { print }
' "$db" > "$tmp/installed"
cat "$tmp/installed" > "$db"
