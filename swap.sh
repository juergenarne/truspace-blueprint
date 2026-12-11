#!/usr/bin/env bash
#
# Legt eine Swap-Datei an und macht sie dauerhaft (übersteht Reboots).
#
#   sudo ./swap.sh        # 8G (Standard)
#   sudo ./swap.sh 4G     # andere Größe
#
# Mehrfach ausführen ist ungefährlich: Ist /swapfile schon aktiv, passiert nichts.
#
set -euo pipefail

SIZE="${1:-8G}"
SWAPFILE="/swapfile"
SWAPPINESS=10

[[ $EUID -eq 0 ]] || { echo "Bitte mit sudo ausführen." >&2; exit 1; }
[[ "$SIZE" =~ ^[0-9]+[MG]$ ]] || { echo "Größe bitte wie 8G oder 4096M angeben." >&2; exit 1; }

if swapon --show=NAME --noheadings | grep -qx "$SWAPFILE"; then
  echo "✓ $SWAPFILE ist schon aktiv – nichts zu tun."
else
  [[ -e "$SWAPFILE" ]] && { echo "$SWAPFILE existiert, ist aber nicht aktiv. Bitte erst prüfen." >&2; exit 1; }
  echo "==> Lege $SIZE Swap unter $SWAPFILE an"
  fallocate -l "$SIZE" "$SWAPFILE"
  chmod 600 "$SWAPFILE"
  mkswap "$SWAPFILE" >/dev/null
  swapon "$SWAPFILE"
  echo "✓ Swap aktiv"
fi

if ! grep -qE "^${SWAPFILE}\s" /etc/fstab; then
  echo "$SWAPFILE none swap sw 0 0" >> /etc/fstab
  echo "✓ Eintrag in /etc/fstab ergänzt"
fi

echo "vm.swappiness=$SWAPPINESS" > /etc/sysctl.d/99-swap.conf
sysctl -q -p /etc/sysctl.d/99-swap.conf
echo "✓ vm.swappiness=$SWAPPINESS"

echo
free -h
