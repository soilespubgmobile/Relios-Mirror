#!/bin/bash
# Relios Mirror for macOS: builds "Relios Mirror.app" (universal: Apple silicon and Intel), zipped to
# dist-mac/ReliosMirror-mac.zip. Runs on a Mac with the Xcode command line tools and Homebrew (only for build
# tools: cmake, ninja, pkgconf, nasm); the GitHub workflow runs it.
#
#   bash paketle-mac.sh
#
# Everything the program uses is built here from fixed commits, once for arm64 and once for x86_64, and linked
# into the two program files (static libraries): the app needs nothing but macOS itself, and has no library file
# that could be missing or of another version.
#   SDL2 2.32.10, SDL2_ttf 2.24.0, FreeType 2.14.3 (fonts), x264 (stable), FFmpeg 9.0.2 (the version of the Windows
#   build; only the H.264/HEVC/AAC decoders, Apple's VideoToolbox, x264, AAC, PNG, MP4/MOV/MKV), OpenSSL 3.5.9 (the
#   receiver's cryptography)
# The two halves are joined with lipo. The half of the machine running this is then tested for real: the program's
# own self-test (fonts, decoders, encoders), and the receiver for a few seconds (it must listen on its port and be
# seen through Bonjour). The other half is the same source code, built for the other processor.
# The app is signed ad hoc (no Apple Developer account): macOS asks once before opening it (see BENIOKU.txt).
set -euo pipefail
# (macOS's own bash is 3.2: an empty array is "unbound" there under set -u, hence ${a[@]+"${a[@]}"} below)
cd "$(dirname "$0")"
ROOT=$PWD
WORK=$ROOT/build-mac
OUT=$ROOT/dist-mac
APP="$OUT/Relios Mirror.app"
JOBS=$(sysctl -n hw.ncpu)
HOST_ARCH=$(uname -m)
ARCHS="arm64 x86_64"

mkdir -p "$WORK/src"
step() { printf '\n=== %s\n' "$*"; }
# shellcheck source=mac-kitapliklar.sh
. "$ROOT/mac-kitapliklar.sh"
if [ "${1:-}" = --only-libraries ]; then
	build_libraries
	exit 0
fi

build_app() {
	rm -rf "$B/app"
	cmake -S "$ROOT" -B "$B/app" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
		-DCMAKE_PREFIX_PATH="$P" -DOPENSSL_ROOT_DIR="$P" -DOPENSSL_USE_STATIC_LIBS=TRUE >"$B/app.log" 2>&1 ||
		{ tail -40 "$B/app.log"; return 1; }
	if ! cmake --build "$B/app" >>"$B/app.log" 2>&1; then
		grep -E "error|undefined|ld:" "$B/app.log" | head -60
		return 1
	fi
	grep -E "warning:" "$B/app.log" | grep -E "viewer/|receiver/receiver.c|dnssd_bonjour" | sort -u | head -40 || true
	test -x "$B/app/bin/ReliosMirror" && test -x "$B/app/bin/relios-airplay-receiver"
}

build_libraries
for ARCH in $ARCHS; do
	P=$WORK/deps-$ARCH
	B=$WORK/build-$ARCH
	mkdir -p "$B"
	export PKG_CONFIG_PATH="$P/lib/pkgconfig"
	export PKG_CONFIG_LIBDIR="$P/lib/pkgconfig"
	step "Relios Mirror ($ARCH)"
	build_app
done

step "The app"
VERSION=$(sed -n 's/^#define APP_VERSION "\([0-9][0-9.]*\)".*$/\1/p' viewer/version.h | head -1)
test -n "$VERSION"
rm -rf "$OUT"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
for exe in ReliosMirror relios-airplay-receiver; do
	lipo -create -output "$APP/Contents/MacOS/$exe" "$WORK/build-arm64/app/bin/$exe" "$WORK/build-x86_64/app/bin/$exe"
	lipo -info "$APP/Contents/MacOS/$exe"
done
cp assets/logo.bmp BENIOKU.txt LICENSE "$APP/Contents/Resources/"

# the icon, from the program's logo
ICONSET="$WORK/app.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
sips -s format png assets/logo.bmp --out "$WORK/logo.png" >/dev/null
for size in 16 32 128 256 512; do
	sips -z $size $size "$WORK/logo.png" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
	sips -z $((size * 2)) $((size * 2)) "$WORK/logo.png" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/app.icns"

cat >"$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key><string>Relios Mirror</string>
	<key>CFBundleDisplayName</key><string>Relios Mirror</string>
	<key>CFBundleIdentifier</key><string>com.relios.mirror</string>
	<key>CFBundleExecutable</key><string>ReliosMirror</string>
	<key>CFBundleIconFile</key><string>app</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$VERSION</string>
	<key>CFBundleVersion</key><string>$VERSION</string>
	<key>CFBundleDevelopmentRegion</key><string>tr</string>
	<key>LSMinimumSystemVersion</key><string>$MACOSX_DEPLOYMENT_TARGET</string>
	<key>LSApplicationCategoryType</key><string>public.app-category.video</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>NSAppSleepDisabled</key><true/>
	<key>NSLocalNetworkUsageDescription</key>
	<string>iPad'in ekranını yansıtmak için Relios Mirror'ın yerel ağdaki cihazlarla bağlantı kurması gerekiyor.</string>
	<key>NSBonjourServices</key>
	<array><string>_airplay._tcp</string><string>_raop._tcp</string></array>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist"

step "Checks: the programs need nothing but macOS"
bad=0
for f in "$APP/Contents/MacOS/"*; do
	for a in $ARCHS; do
		while read -r dep _; do
			case "$dep" in
			/System/Library/* | /usr/lib/*) ;;
			*)
				echo "not part of macOS: $(basename "$f") ($a) -> $dep"
				bad=1
				;;
			esac
		done < <(otool -arch "$a" -L "$f" | tail -n +2)
		minos=$(otool -arch "$a" -l "$f" | awk '/LC_BUILD_VERSION/{b=1} b && /minos/{print $2; exit}')
		echo "$(basename "$f") ($a): macOS $minos and later"
	done
done
test $bad = 0

step "Checks: both halves hold the same codecs (only the $HOST_ARCH half runs here)"
codecs() { # <arch>: FFmpeg's decoders, encoders, hardware decoders, parsers and muxers built into the program
	nm -arch "$1" -U "$APP/Contents/MacOS/ReliosMirror" | awk '{print $NF}' |
		{ grep -E '^_ff_[a-z0-9_]+_(decoder|encoder|hwaccel|parser|muxer)$' || true; } | sort -u
}
codecs arm64 >"$WORK/codecs-arm64.txt"
codecs x86_64 >"$WORK/codecs-x86_64.txt"
tr '\n' ' ' <"$WORK/codecs-arm64.txt"
echo
diff "$WORK/codecs-arm64.txt" "$WORK/codecs-x86_64.txt"
for want in _ff_h264_decoder _ff_hevc_decoder _ff_aac_decoder _ff_h264_videotoolbox_hwaccel \
	_ff_hevc_videotoolbox_hwaccel _ff_h264_videotoolbox_encoder _ff_libx264_encoder _ff_aac_encoder _ff_png_encoder \
	_ff_mp4_muxer _ff_mov_muxer _ff_matroska_muxer; do
	grep -qx "$want" "$WORK/codecs-arm64.txt" || { echo "the arm64 half has no $want"; exit 1; }
done
echo "both halves: the same $(wc -l <"$WORK/codecs-arm64.txt" | tr -d ' ') codecs"

step "Signing (ad hoc)"
codesign --force --sign - --timestamp=none "$APP/Contents/MacOS/relios-airplay-receiver"
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

step "Checks: the $HOST_ARCH half, for real"
set +e
"$APP/Contents/MacOS/ReliosMirror" --selftest
self=$?
"$APP/Contents/MacOS/relios-airplay-receiver" --make-key "$WORK/selftest-key.pem"
recv=$?
# the receiver for a few seconds: it must listen on its port and be seen through Bonjour
LIVE="$WORK/live"
rm -rf "$LIVE"
mkdir -p "$LIVE"
cp "$WORK/selftest-key.pem" "$LIVE/receiver-key.pem" 2>/dev/null
(
	cd "$LIVE"
	{
		printf 'name Relios Mirror Sinama\ndeviceid 02:11:22:33:44:55\nkeyfile receiver-key.pem\nsize 1920x1080@60\n'
		printf 'h265 0\nallow_pairing 1\nvisible 1\nhide_connected 0\nstart\n'
		sleep 20
	} | "$APP/Contents/MacOS/relios-airplay-receiver" --serve >/dev/null 2>receiver.log
) &
live_pid=$!
sleep 4
lsof -nP -iTCP:47000 -sTCP:LISTEN >"$LIVE/listen.txt" 2>&1
# Bonjour, checked against a control: dns-sd's own registration of a test service. (Where Bonjour does not work
# on the build machine at all, the control is not seen either: then only the port is checked.)
dns-sd -R "Relios Kontrol" _airplay._tcp local. 49999 >/dev/null 2>&1 &
control_pid=$!
sleep 2
# (through script: dns-sd's output to a file is buffered and would be lost when it is stopped)
script -q "$LIVE/browse.txt" dns-sd -B _airplay._tcp local. >/dev/null 2>&1 &
browse_pid=$!
sleep 4
kill $browse_pid $control_pid 2>/dev/null
pkill -f "dns-sd -B _airplay._tcp" 2>/dev/null
pkill -f "dns-sd -R Relios Kontrol" 2>/dev/null
sleep 1
wait $live_pid
live=0
echo "--- Bonjour, as dns-sd saw it"
cat "$LIVE/browse.txt"
if grep -q "Relios Kontrol" "$LIVE/browse.txt"; then
	grep -q "Relios Mirror Sinama" "$LIVE/browse.txt" || { echo "Bonjour: the receiver not seen (the control was)"; live=1; }
	grep -q "Relios Mirror Sinama" "$LIVE/browse.txt" && echo "Bonjour: the receiver seen"
else
	echo "Bonjour does not work on this build machine (its own test service not seen either): not checked here"
fi
grep -q LISTEN "$LIVE/listen.txt" || { echo "TCP 47000: not listening"; live=1; }
echo "--- receiver log"
cat "$LIVE/receiver.log"
set -e
test $self = 0
test $recv = 0 && test -s "$WORK/selftest-key.pem"
echo "receiver: key made"
test $live = 0
echo "receiver: listening on TCP 47000"

step "Zip"
(cd "$OUT" && ditto -c -k --sequesterRsrc --keepParent "Relios Mirror.app" ReliosMirror-mac.zip)
ls -la "$OUT"
