#!/bin/bash
# Installs the latest Halcyon:
#   curl -fsSL https://raw.githubusercontent.com/IncognitoQuack/halcyon/main/install.sh | bash
# Run it again to update. No admin password is needed.
set -euo pipefail

# Everything is inside a function, so a download cut off half way runs nothing.
main() {
  local base="https://github.com/IncognitoQuack/halcyon/releases/latest/download"
  local tmp dest
  say() { printf '  %s\n' "$1"; }
  fail() { printf '\n  Halcyon was not installed: %s\n\n' "$1" >&2; exit 1; }

  [ "$(uname -s)" = Darwin ] || fail "it only runs on a Mac."
  [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || fail "it needs macOS 14 or newer. This Mac has $(sw_vers -productVersion)."

  tmp="$(mktemp -d)"
  trap "rm -rf '$tmp'" EXIT

  printf '\n'
  say "Downloading Halcyon"
  curl -fsSL --retry 3 -o "$tmp/Halcyon.zip" "$base/Halcyon.zip" || fail "the download failed. Check your connection and try again."
  curl -fsSL --retry 3 -o "$tmp/Halcyon.zip.sha256" "$base/Halcyon.zip.sha256" || fail "the checksum could not be downloaded."
  (cd "$tmp" && shasum -a 256 -c Halcyon.zip.sha256 >/dev/null 2>&1) || fail "the download is damaged. Please try again."

  ditto -x -k "$tmp/Halcyon.zip" "$tmp/new" || fail "the download could not be opened."
  codesign --verify --deep "$tmp/new/Halcyon.app" 2>/dev/null || fail "the app is damaged. Please try again."

  dest=/Applications
  if [ ! -w "$dest" ]; then dest="$HOME/Applications"; mkdir -p "$dest"; fi

  if pgrep -x Halcyon >/dev/null; then
    say "Closing the running copy"
    pkill -x Halcyon || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x Halcyon >/dev/null || break; sleep 0.5; done
  fi

  say "Installing to $dest"
  # The old copy is kept until the new one is in place.
  if [ -e "$dest/Halcyon.app" ]; then mv "$dest/Halcyon.app" "$tmp/old.app" || fail "the old copy could not be replaced."; fi
  if ! ditto "$tmp/new/Halcyon.app" "$dest/Halcyon.app"; then
    rm -rf "$dest/Halcyon.app"
    [ -e "$tmp/old.app" ] && mv "$tmp/old.app" "$dest/Halcyon.app"
    fail "it could not be copied to $dest. Any earlier copy was put back."
  fi

  [ -n "${HALCYON_NO_OPEN:-}" ] || open "$dest/Halcyon.app"
  say "Done. Halcyon is in $dest."
  printf '\n'
}

main "$@"
