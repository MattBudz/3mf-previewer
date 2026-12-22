#!/bin/bash
# ./build.sh          Builds "3MF Previewer.app" in build/ for this Mac
# ./build.sh install  Also installs it in ~/Applications
# ./build.sh release  Builds for Intel and Apple silicon, and creates a .dmg for GitHub Releases
# ./build.sh tool     Builds only build/render3mf, the command-line test renderer
set -euo pipefail
cd "$(dirname "$0")"

COMMAND="${1:-build}"
NAME="3MF Previewer"
APP="build/$NAME.app"
INSTALLED="$HOME/Applications/$NAME.app"
VERSION=$(plutil -extract CFBundleShortVersionString raw Resources/App-Info.plist)
BUILD=$(plutil -extract CFBundleVersion raw Resources/App-Info.plist)
ARCHS=("$(uname -m)")

case "$COMMAND" in
build | install | release | tool) ;;
*)
  echo "Usage: ./build.sh [install | release | tool]" >&2
  exit 2
  ;;
esac
if [[ "$COMMAND" == "release" ]]; then ARCHS=(x86_64 arm64); fi

compile() { # output, swiftc arguments...
  local output="$1" arch
  shift
  local parts=()
  for arch in "${ARCHS[@]}"; do
    swiftc -O -swift-version 5 -target "$arch-apple-macos12.0" "$@" -o "$output.$arch"
    parts+=("$output.$arch")
  done
  lipo -create "${parts[@]}" -output "$output"
  rm "${parts[@]}"
}

build_extension() { # name, source folder
  local bundle="$APP/Contents/PlugIns/$1.appex"
  mkdir -p "$bundle/Contents/MacOS"
  cp "Resources/$1-Info.plist" "$bundle/Contents/Info.plist"
  # The version is set in one place, App-Info.plist.
  plutil -insert CFBundleShortVersionString -string "$VERSION" "$bundle/Contents/Info.plist"
  plutil -insert CFBundleVersion -string "$BUILD" "$bundle/Contents/Info.plist"
  compile "$bundle/Contents/MacOS/$1" -parse-as-library -application-extension -module-name "$1" \
    -Xlinker -e -Xlinker _NSExtensionMain Sources/Core/*.swift "Sources/$2"/*.swift
  codesign --force --sign - --options runtime --entitlements Resources/Extension.entitlements "$bundle"
}

if [[ "$COMMAND" == "tool" ]]; then
  mkdir -p build
  compile build/render3mf Sources/Core/*.swift Sources/RenderTool/main.swift
  exit
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/PlugIns" "$APP/Contents/Resources"
cp Resources/App-Info.plist "$APP/Contents/Info.plist"
cp LICENSE "$APP/Contents/Resources/LICENSE"

build_extension PreviewExtension Preview & preview=$!
build_extension ThumbnailExtension Thumbnail & thumbnail=$!
compile "$APP/Contents/MacOS/$NAME" Sources/App/main.swift & app=$!
wait $preview; wait $thumbnail; wait $app
codesign --force --sign - --options runtime --entitlements Resources/App.entitlements "$APP"
codesign --verify --deep --strict "$APP"
echo "Built $APP (${ARCHS[*]})"

case "$COMMAND" in
install)
  mkdir -p "$HOME/Applications"
  rm -rf "$INSTALLED"
  mv "$APP" "$INSTALLED" # Move, so that macOS does not find two copies.
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$INSTALLED"
  pluginkit -a "$INSTALLED/Contents/PlugIns/PreviewExtension.appex"
  pluginkit -a "$INSTALLED/Contents/PlugIns/ThumbnailExtension.appex"
  qlmanage -r >/dev/null 2>&1
  qlmanage -r cache >/dev/null 2>&1
  echo "Installed $INSTALLED"
  ;;
release)
  dmg="build/3MF-Previewer-$VERSION.dmg"
  rm -rf build/dmg "$dmg"
  mkdir build/dmg
  mv "$APP" build/dmg/
  ln -s /Applications build/dmg/Applications
  hdiutil create -quiet -volname "$NAME" -srcfolder build/dmg -format UDZO "$dmg"
  rm -rf build/dmg
  echo "Created $dmg"
  shasum -a 256 "$dmg"
  ;;
esac
