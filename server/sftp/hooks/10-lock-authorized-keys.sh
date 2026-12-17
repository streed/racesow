#!/bin/sh
# atmoz/sftp runs every executable in /etc/sftp.d/ on EVERY container start,
# after create-sftp-user has built each jail's authorized_keys and before sshd
# starts. Two hardening steps (finding I-3):
#
#  1. Prefix every key with `restrict` (no port/agent/X11 forwarding, no pty,
#     no user-rc) so the key can do nothing but the sftp subsystem.
#  2. Make /home/<user>/.ssh and authorized_keys root-owned and read-only to the
#     user. atmoz chowns authorized_keys to the jail user, and the chroot root is
#     the user's home, so an uploader could otherwise rewrite their own
#     authorized_keys (drop `restrict`, add keys that survive until recreate).
#     sshd StrictModes accepts root-owned files.
set -eu
for home in /home/*; do
  ak="$home/.ssh/authorized_keys"
  [ -f "$ak" ] || continue
  tmp="$(mktemp)"
  # comments/blank lines pass through; key lines get `restrict ` unless present
  sed -E '/^[[:space:]]*(#|$)/!{/^restrict[ ,]/!s/^/restrict /}' "$ak" > "$tmp"
  cat "$tmp" > "$ak"
  rm -f "$tmp"
  chown root:root "$home/.ssh" "$ak"
  chmod 755 "$home/.ssh"
  chmod 644 "$ak"
  echo "[10-lock-authorized-keys] locked $ak ($(grep -c '^restrict ' "$ak") keys)"
done
