#!/bin/sh
# Собирает установочный образ MacRDP-<версия>.dmg из сборки пресета
# macrdp-arm64-release:
#
#   cmake --preset macrdp-arm64-release
#   cmake --build --preset macrdp-arm64-release
#   client/Mac/cli/package-macrdp.sh 1.0.0 [каталог-вывода]
#
# Все сторонние библиотеки (OpenSSL, FFmpeg, json-c, libusb, libpng) копируются
# внутрь приложения, поэтому на другом Mac Homebrew не нужен. Подпись ad-hoc:
# при первом запуске macOS попросит подтвердить открытие (см. README).
set -eu

VERSION="${1:?укажите версию, например 1.0.0}"
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
BUILD="$ROOT/build/mac-arm64-release-arm"
OUT="${2:-$BUILD/macrdp-release}"
SOURCE_APP="$BUILD/client/Mac/cli/MacRDP.app"
STAGE="$OUT/stage"
APP="$STAGE/MacRDP.app"
DMG="$OUT/MacRDP-$VERSION.dmg"

[ -d "$SOURCE_APP" ] || { echo "Нет $SOURCE_APP — сначала соберите проект" >&2; exit 1; }

rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
cp -R "$SOURCE_APP" "$APP"
cp "$ROOT/client/Mac/cli/MacRDP.icns" "$APP/Contents/Resources/MacRDP.icns"

PLIST="$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable MacRDP" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleName MacRDP" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleIconFile MacRDP.icns" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$PLIST"
MINOS="$(otool -l "$APP/Contents/MacOS/MacRDP" | awk '/minos/{print $2; exit}')"
/usr/libexec/PlistBuddy -c "Delete :LSMinimumSystemVersion" "$PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :LSMinimumSystemVersion string $MINOS" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :NSHumanReadableCopyright MacRDP. Основано на FreeRDP (Apache License 2.0)." "$PLIST"

BREW="$(brew --prefix 2>/dev/null || echo /opt/homebrew)"
SEARCH="$BUILD/client/Mac;$BUILD/client/common;$BUILD/libfreerdp;$BUILD/winpr/libwinpr"
for lib in ffmpeg openssl@3 json-c libusb libpng; do
	SEARCH="$SEARCH;$BREW/opt/$lib/lib"
done
cmake -DAPP="$APP" -DSEARCH_DIRS="$SEARCH" -P "$ROOT/cmake/PackageMacRDP.cmake"

# Приложение не должно ссылаться на Homebrew или на дерево сборки.
LEAKS="$(find "$APP/Contents" -type f \( -perm -u+x -o -name '*.dylib' \) -exec otool -L {} + 2>/dev/null |
	grep -E "^\s+($BREW|$ROOT|/usr/local)" || true)"
if [ -n "$LEAKS" ]; then
	echo "Внешние ссылки остались:" >&2
	echo "$LEAKS" >&2
	exit 1
fi

codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"

cp "$ROOT/LICENSE" "$STAGE/LICENSE.txt"
ln -s /Applications "$STAGE/Программы"
hdiutil create -quiet -volname "MacRDP $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"
rm -rf "$STAGE"
shasum -a 256 "$DMG"
