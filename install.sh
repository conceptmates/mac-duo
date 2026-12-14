#!/bin/bash
# Install or update Mac Duo from the latest GitHub release.
#
#   curl -fsSL https://raw.githubusercontent.com/conceptmates/mac-duo/main/install.sh | bash            # viewer
#   curl -fsSL https://raw.githubusercontent.com/conceptmates/mac-duo/main/install.sh | bash -s host    # host
#   … | bash -s both                                                                                  # both apps
#
# Apple-silicon Macs get the arm64 build, Intel Macs the universal one.
set -euo pipefail

REPO="conceptmates/mac-duo"
WHAT="${1:-viewer}"
VERSION="${MACDUO_VERSION:-latest}"

case "$WHAT" in
  viewer|view) apps=("Mac Duo") ;;
  host)        apps=("Mac Duo Host") ;;
  both|all)    apps=("Mac Duo Host" "Mac Duo") ;;
  *) echo "usage: install.sh [viewer|host|both]" >&2; exit 2 ;;
esac

[ "$(uname -s)" = Darwin ] || { echo "Mac Duo needs macOS." >&2; exit 1; }
major=$(sw_vers -productVersion | cut -d. -f1)
[ "$major" -ge 14 ] || { echo "Mac Duo needs macOS 14 or later." >&2; exit 1; }

[ "$(uname -m)" = arm64 ] && flavor=arm64 || flavor=universal
if [ "$VERSION" = latest ]; then base="https://github.com/$REPO/releases/latest/download"
else base="https://github.com/$REPO/releases/download/v${VERSION#v}"; fi

dest=/Applications
[ -w "$dest" ] || { dest="$HOME/Applications"; mkdir -p "$dest"; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for app in "${apps[@]}"; do
  asset="${app// /-}-$flavor.zip"
  echo "==> Downloading $app ($flavor)"
  curl -fL --progress-bar -o "$tmp/$asset" "$base/$asset"

  # Quit a running copy so it can be replaced.
  osascript -e "quit app \"$app\"" >/dev/null 2>&1 || true
  sleep 1

  echo "==> Installing to $dest/$app.app"
  rm -rf "$dest/$app.app"
  ditto -x -k "$tmp/$asset" "$dest"
  # The apps are signed with Mac Duo's own certificate, not notarized by Apple.
  xattr -dr com.apple.quarantine "$dest/$app.app" 2>/dev/null || true
  open "$dest/$app.app"
done

echo "==> Done."
if [ "$WHAT" != viewer ] && [ "$WHAT" != view ]; then
  echo "    Host: allow Screen Recording and Accessibility when its window asks, then relaunch it."
fi
if [ "$WHAT" != host ]; then
  echo "    Viewer: enter the pairing code from the host's menu-bar icon."
fi
