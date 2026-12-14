#!/bin/bash
# Publish a release: build on the build Mac, upload zips to GitHub, update the Homebrew tap.
#
#   tools/release.sh            # uses the version in VERSION
#   tools/release.sh --tap-only # only rewrite the Homebrew casks for that version
#
# Settings (env or a git-ignored .release.env next to VERSION):
#   BUILD_HOST  ssh host that builds and signs (default: local build)
#   BUILD_DIR   checkout path on BUILD_HOST, relative to its home (default: macduo-build)
#   TAP_REPO    Homebrew tap repo (default: conceptmates/homebrew-macduo)
set -euo pipefail
cd "$(dirname "$0")/.."
[ -f .release.env ] && . ./.release.env

REPO="conceptmates/mac-duo"
TAP_REPO="${TAP_REPO:-conceptmates/homebrew-macduo}"
BUILD_DIR="${BUILD_DIR:-macduo-build}"
VER=$(cat VERSION)
TAG="v$VER"

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
sha() { shasum -a 256 "$out/$1" | cut -d' ' -f1; }

TAP_ONLY=0
[ "${1:-}" = --tap-only ] && TAP_ONLY=1   # rewrite the casks for an existing release
if [ $TAP_ONLY = 1 ]; then
  gh release download "$TAG" -R "$REPO" -D "$out" -p '*.zip'
else
[ -z "$(git status --porcelain)" ] || { echo "Commit your changes first." >&2; exit 1; }
gh release view "$TAG" -R "$REPO" >/dev/null 2>&1 && { echo "$TAG already released; bump VERSION." >&2; exit 1; }

zip_all='cd dist && mkdir -p release &&
  ditto -c -k --keepParent "Mac Duo.app"            "release/Mac-Duo-universal.zip" &&
  ditto -c -k --keepParent "Mac Duo Host.app"       "release/Mac-Duo-Host-universal.zip" &&
  ditto -c -k --keepParent "arm64/Mac Duo.app"      "release/Mac-Duo-arm64.zip" &&
  ditto -c -k --keepParent "arm64/Mac Duo Host.app" "release/Mac-Duo-Host-arm64.zip"'

echo "==> Building $TAG"
if [ -n "${BUILD_HOST:-}" ]; then
  git archive HEAD | ssh "$BUILD_HOST" "rm -rf ~/$BUILD_DIR.src && mkdir -p ~/$BUILD_DIR.src && tar xf - -C ~/$BUILD_DIR.src &&
    rsync -a --delete --exclude .build ~/$BUILD_DIR.src/ ~/$BUILD_DIR/ && rm -rf ~/$BUILD_DIR.src"
  ssh "$BUILD_HOST" "cd ~/$BUILD_DIR && ./build.sh >/dev/null && $zip_all"
  ssh "$BUILD_HOST" "cd ~/$BUILD_DIR/dist/release && tar cf - *.zip" | tar xf - -C "$out"
else
  ./build.sh >/dev/null
  (eval "$zip_all") && cp dist/release/*.zip "$out/"
fi

echo "==> Publishing GitHub release $TAG"
git tag -a "$TAG" -m "Mac Duo $VER" 2>/dev/null || true
git push -q origin "$TAG"
gh release create "$TAG" -R "$REPO" --title "Mac Duo $VER" --notes "Install:

\`\`\`sh
brew install --cask conceptmates/macduo/mac-duo        # viewer
brew install --cask conceptmates/macduo/mac-duo-host   # host (the Mac being controlled)
\`\`\`

or

\`\`\`sh
curl -fsSL https://raw.githubusercontent.com/$REPO/main/install.sh | bash          # viewer
curl -fsSL https://raw.githubusercontent.com/$REPO/main/install.sh | bash -s host  # host
\`\`\`

\`-arm64\` zips are for Apple silicon, \`-universal\` for Intel (and work on Apple silicon too)." \
  "$out"/*.zip
fi

echo "==> Updating tap $TAP_REPO"
tap=$(mktemp -d)
gh repo clone "$TAP_REPO" "$tap" -- -q
mkdir -p "$tap/Casks"

cask() { # token app-name bundle-id description arm-zip intel-zip zap-extra
  cat > "$tap/Casks/$1.rb" <<EOF
cask "$1" do
  version "$VER"

  on_arm do
    sha256 "$(sha "$5")"

    url "https://github.com/$REPO/releases/download/v#{version}/$5"
  end
  on_intel do
    sha256 "$(sha "$6")"

    url "https://github.com/$REPO/releases/download/v#{version}/$6"
  end

  name "$2"
  desc "$4"
  homepage "https://github.com/$REPO"

  depends_on macos: :sonoma

  app "$2.app"

  # Signed with Mac Duo's own certificate, not notarized by Apple, so clear the quarantine flag
  # or Gatekeeper refuses to open it. No install step can do this yet, so this stays a postflight.
  postflight do
    system_command "/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", "#{appdir}/$2.app"]
  end

  uninstall quit:       "$3",
            login_item: "$2"

  zap trash: [$7
    "~/Library/Logs/Beam",
    "~/Library/Preferences/$3.plist",
  ]
end
EOF
}
cask mac-duo      "Mac Duo"      dev.beam.view "Screen, keyboard and mouse sharing over a direct Wi-Fi link" \
  Mac-Duo-arm64.zip Mac-Duo-universal.zip ""
cask mac-duo-host "Mac Duo Host" dev.beam.host "Share this computer's screen, keyboard and mouse with a viewer" \
  Mac-Duo-Host-arm64.zip Mac-Duo-Host-universal.zip '
    "~/Library/Application Support/Beam",'

(cd "$tap" && git add -A && git commit -qm "mac-duo $VER" && git push -q)
rm -rf "$tap"
echo "==> Released $TAG"
