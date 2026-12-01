#!/usr/bin/env bash
# Build a UOS 1070 (arm64) .deb package for Joplin Desktop.
#
# Why this script exists:
#   - UOS 1070 needs Electron to start with `--ozone-platform=x11` for the
#     Chinese input method to work. electron-builder injects
#     `linux.executableArgs` into the generated .desktop Exec line, which is
#     the reliable way to make every launcher use that flag.
#   - The main CI intentionally skips desktop builds on arm64. This script
#     uses a dedicated arm64 runner and skips install-time native builds,
#     then rebuilds modules against Electron for arm64.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
DESKTOP_DIR="$ROOT_DIR/packages/app-desktop"
DIST_DIR="$DESKTOP_DIR/dist"
PKG_JSON="$DESKTOP_DIR/package.json"

source "$SCRIPT_DIR/retry.sh"

cd "$ROOT_DIR"

echo "== UOS 1070 arm64 build =="
echo "uname -m: $(uname -m)"
echo "node:     $(node -v)"
echo "yarn:     $(yarn -v)"

if [ "$(uname -m)" != "aarch64" ]; then
	echo "Error: this script must run on an arm64 (aarch64) runner." >&2
	exit 1
fi

export IS_CONTINUOUS_INTEGRATION=1
export BUILD_SEQUENCIAL=1
export USE_HARD_LINKS=false
export npm_config_arch=arm64
export npm_config_target_arch=arm64

# Native modules fail to build for the host Node ABI on arm64. Skip install
# scripts, then rebuild native modules for Electron/arm64 BEFORE building the
# workspace: esbuild resolves keytar.node during bundling, so rebuilding only
# inside `yarn dist` would be too late.
retry 5 15 env YARN_ENABLE_SCRIPTS=0 yarn install

cd "$DESKTOP_DIR"
retry yarn electronRebuild
cd "$ROOT_DIR"
retry yarn gulp build

cd "$DESKTOP_DIR"

cp "$PKG_JSON" "$PKG_JSON.uos-backup"
restore_package_json() {
	if [ -f "$PKG_JSON.uos-backup" ]; then
		mv -f "$PKG_JSON.uos-backup" "$PKG_JSON"
	fi
}
trap restore_package_json EXIT

node - <<'NODE'
const fs = require('fs');

const path = 'package.json';
const pkg = JSON.parse(fs.readFileSync(path, 'utf8'));

pkg.build.linux = pkg.build.linux || {};
pkg.build.deb = pkg.build.deb || {};

// Use the same Debian package name as upstream Joplin. Using a different
// name made dpkg treat it as a separate package and refuse to overwrite
// files owned by the installed `joplin` package.
pkg.build.deb.packageName = 'joplin';
pkg.build.linux.artifactName = 'Joplin-${version}-uos1070-arm64.${ext}';

// Only build a native arm64 .deb.
pkg.build.linux.target = [{ target: 'deb', arch: ['arm64'] }];
pkg.build.linux.defaultArch = 'arm64';

// Makes Chinese IME work on UOS: electron-builder writes this into the
// generated .desktop Exec line (e.g. Exec=/opt/Joplin/joplin --ozone-platform=x11 %U).
pkg.build.linux.executableArgs = ['--ozone-platform=x11'];

// The upstream hook requires an AppImage. We build a deb-only package here.
delete pkg.build.afterAllArtifactBuild;

fs.writeFileSync(path, `${JSON.stringify(pkg, null, 2)}\n`);
NODE

retry yarn dist --linux --arm64 --publish=never

deb_path=$(find "$DIST_DIR" -maxdepth 1 -type f -name '*uos1070-arm64.deb' -print -quit)
if [ -z "$deb_path" ]; then
	echo "Error: UOS arm64 .deb was not found in $DIST_DIR" >&2
	ls -la "$DIST_DIR" || true
	exit 1
fi

# actions/upload-artifact rejects paths containing "." or ".." segments.
deb_path="$(realpath "$deb_path")"
sha_path="${deb_path}.sha256"

pkg_name=$(dpkg-deb -f "$deb_path" Package)
pkg_arch=$(dpkg-deb -f "$deb_path" Architecture)

if [ "$pkg_name" != "joplin" ]; then
	echo "Error: expected package name 'joplin', got '$pkg_name'" >&2
	exit 1
fi

if [ "$pkg_arch" != "arm64" ]; then
	echo "Error: expected architecture 'arm64', got '$pkg_arch'" >&2
	exit 1
fi

desktop_entry=$(dpkg-deb --fsys-tarfile "$deb_path" | tar -xO --wildcards '*/usr/share/applications/*.desktop')
if ! printf '%s\n' "$desktop_entry" | grep -Eq '^Exec=.*--ozone-platform=x11'; then
	echo "Error: generated .desktop file does not contain --ozone-platform=x11" >&2
	printf '%s\n' "$desktop_entry" >&2
	exit 1
fi

sha256sum "$deb_path" > "$sha_path"

echo "Package:     $deb_path"
echo "Name:        $pkg_name"
echo "Architecture: $pkg_arch"
echo "Desktop Exec: $(printf '%s\n' "$desktop_entry" | grep -E '^Exec=')"
echo "Checksum:    $sha_path"

if [ -n "${GITHUB_OUTPUT:-}" ]; then
	# Use workspace-relative paths. upload-artifact rejects ".." segments,
	# and gh release upload runs from the workspace root.
	echo "deb=${deb_path#"$ROOT_DIR"/}" >> "$GITHUB_OUTPUT"
	echo "sha256=${sha_path#"$ROOT_DIR"/}" >> "$GITHUB_OUTPUT"
fi
