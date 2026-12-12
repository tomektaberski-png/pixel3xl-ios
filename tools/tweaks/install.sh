#!/bin/bash
# Install debs (ElleKit, tweaks) on the running phone through bluesh, with
# Procursus dpkg in /var/jb. Usage: tools/tweaks/install.sh A.deb [B.deb ...]
set -euo pipefail
cd "$(dirname "$0")/../.."
[ $# -ge 1 ] || { sed -n 2,3p "$0"; exit 1; }
SH="python3 tools/bluesh.py"
ENV="/var/jb/usr/bin/env PATH=/var/jb/usr/bin:/var/jb/bin:/var/jb/usr/sbin:/var/jb/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
remote=()
for d in "$@"; do
  r=/private/var/tmp/$(basename "$d")
  $SH put "$d" "$r" 644
  remote+=("$r")
done
$SH run $ENV dpkg -i "${remote[@]}"
$SH run $ENV rm -f "${remote[@]}"
