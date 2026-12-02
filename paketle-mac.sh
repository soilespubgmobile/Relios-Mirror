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
export MACOSX_DEPLOYMENT_TARGET=13.0
JOBS=$(sysctl -n hw.ncpu)
HOST_ARCH=$(uname -m)
ARCHS="arm64 x86_64"

SDL_COMMIT=5d249570393f7a37e037abf22cd6012a4cc56a71      # SDL release-2.32.10
TTF_COMMIT=2a891473eaf05ba1707a4b7913e6c4db7de7458a      # SDL_ttf release-2.24.0
FREETYPE_COMMIT=0a0221a1347e2f1e07c395263540026e9a0aa7c7 # FreeType VER-2-14-3
X264_COMMIT=31e19f92f00c7003fa115047ce50978bc98c3a0d     # x264 stable (GitHub mirror of VideoLAN's)
FFMPEG_COMMIT=946fcce07b6dcd0331c8cc609192aeff5e1924f8   # FFmpeg n9.0.2
OPENSSL_COMMIT=45e844fa2a14ec92d146bd8f5778ac130b6625fb  # OpenSSL openssl-3.5.9

mkdir -p "$WORK/src"
step() { printf '\n=== %s\n' "$*"; }

# a repository at one commit (checked after the fetch)
fetch() { # <name> <url> <commit>
	local dir="$WORK/src/$1"
	if [ ! -d "$dir/.git" ]; then
		git init -q "$dir"
		git -C "$dir" remote add origin "$2"
	fi
	if [ "$(git -C "$dir" rev-parse -q --verify HEAD 2>/dev/null || true)" != "$3" ]; then
		git -C "$dir" fetch -q --depth 1 origin "$3"
		git -C "$dir" checkout -q --force FETCH_HEAD
	fi
	test "$(git -C "$dir" rev-parse HEAD)" = "$3"
}

fetch SDL https://github.com/libsdl-org/SDL "$SDL_COMMIT"
fetch SDL_ttf https://github.com/libsdl-org/SDL_ttf "$TTF_COMMIT"
fetch freetype https://github.com/freetype/freetype "$FREETYPE_COMMIT"
fetch x264 https://github.com/mirror/x264 "$X264_COMMIT"
fetch FFmpeg https://github.com/FFmpeg/FFmpeg "$FFMPEG_COMMIT"
fetch openssl https://github.com/openssl/openssl "$OPENSSL_COMMIT"

# builds one dependency into $P once (a mark file remembers it)
once() { # <name> <commit> <command...>
	local mark="$P/.built-$1-$2"
	[ -f "$mark" ] && return 0
	step "$1 ($ARCH)"
	"${@:3}"
	touch "$mark"
}

cmake_dep() { # <source> <build dir> <cmake options...>
	cmake -S "$1" -B "$2" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$P" \
		-DCMAKE_PREFIX_PATH="$P" -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
		-DCMAKE_POSITION_INDEPENDENT_CODE=ON "${@:3}" >"$2.log" 2>&1 || { tail -40 "$2.log"; return 1; }
	cmake --build "$2" >>"$2.log" 2>&1 || { tail -60 "$2.log"; return 1; }
	cmake --install "$2" >>"$2.log" 2>&1
}

build_freetype() {
	rm -rf "$B/freetype"
	cmake_dep "$WORK/src/freetype" "$B/freetype" -DBUILD_SHARED_LIBS=OFF -DFT_DISABLE_ZLIB=ON -DFT_DISABLE_BZIP2=ON \
		-DFT_DISABLE_PNG=ON -DFT_DISABLE_HARFBUZZ=ON -DFT_DISABLE_BROTLI=ON
}

build_sdl() {
	rm -rf "$B/sdl"
	cmake_dep "$WORK/src/SDL" "$B/sdl" -DSDL_SHARED=OFF -DSDL_STATIC=ON -DSDL_TEST=OFF -DSDL_TESTS=OFF
}

build_ttf() {
	rm -rf "$B/ttf"
	cmake_dep "$WORK/src/SDL_ttf" "$B/ttf" -DBUILD_SHARED_LIBS=OFF -DSDL2TTF_VENDORED=OFF -DSDL2TTF_HARFBUZZ=OFF \
		-DSDL2TTF_SAMPLES=OFF -DSDL2TTF_INSTALL=ON
}

build_x264() {
	rm -rf "$B/x264"
	cp -R "$WORK/src/x264" "$B/x264"
	# (arm64: the assembly goes through clang, told the processor; x86_64: through nasm, which needs no such flag)
	local host=aarch64-apple-darwin asflags=(--extra-asflags="-arch arm64")
	[ "$ARCH" = x86_64 ] && host=x86_64-apple-darwin && asflags=()
	(
		cd "$B/x264"
		./configure --prefix="$P" --host="$host" --enable-static --enable-pic --disable-cli --disable-opencl \
			--extra-cflags="-arch $ARCH -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" ${asflags[@]+"${asflags[@]}"} \
			--extra-ldflags="-arch $ARCH -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" >../x264.log 2>&1 ||
			{ tail -30 ../x264.log; tail -30 config.log 2>/dev/null; exit 1; }
		make -j"$JOBS" >>../x264.log 2>&1 || { tail -40 ../x264.log; exit 1; }
		make install-lib-static >>../x264.log 2>&1
	)
}

build_ffmpeg() {
	rm -rf "$B/ffmpeg"
	mkdir -p "$B/ffmpeg"
	local cross=()
	[ "$ARCH" != "$HOST_ARCH" ] && cross=(--enable-cross-compile)
	(
		cd "$B/ffmpeg"
		"$WORK/src/FFmpeg/configure" --prefix="$P" --arch="$ARCH" --target-os=darwin ${cross[@]+"${cross[@]}"} \
			--cc="clang -arch $ARCH" --extra-cflags="-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" \
			--extra-ldflags="-arch $ARCH -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" \
			--pkg-config=pkg-config --pkg-config-flags=--static \
			--enable-static --disable-shared --enable-pic \
			--disable-programs --disable-doc --disable-avdevice --disable-avfilter --disable-network \
			--disable-autodetect --enable-pthreads --enable-zlib --enable-videotoolbox \
			--enable-gpl --enable-libx264 \
			--disable-everything \
			--enable-decoder=h264,hevc,aac \
			--enable-hwaccel=h264_videotoolbox,hevc_videotoolbox \
			--enable-parser=h264,hevc,aac \
			--enable-encoder=libx264,h264_videotoolbox,aac,png \
			--enable-muxer=mp4,mov,matroska \
			--enable-protocol=file \
			--enable-bsfs >../ffmpeg.log 2>&1 || { tail -40 ../ffmpeg.log; tail -60 ffbuild/config.log 2>/dev/null; exit 1; }
		make -j"$JOBS" >>../ffmpeg.log 2>&1 || { tail -60 ../ffmpeg.log; exit 1; }
		make install >>../ffmpeg.log 2>&1
	)
}

build_openssl() {
	rm -rf "$B/openssl"
	mkdir -p "$B/openssl"
	(
		cd "$B/openssl"
		"$WORK/src/openssl/Configure" "darwin64-$ARCH-cc" --prefix="$P" --libdir=lib no-shared no-tests no-docs \
			no-apps no-module no-legacy "-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" >../openssl.log 2>&1 ||
			{ tail -30 ../openssl.log; exit 1; }
		make -j"$JOBS" build_libs >>../openssl.log 2>&1 || { tail -40 ../openssl.log; exit 1; }
		make install_dev >>../openssl.log 2>&1
	)
}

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

for ARCH in $ARCHS; do
	P=$WORK/deps-$ARCH
	B=$WORK/build-$ARCH
	mkdir -p "$P" "$B"
	export PKG_CONFIG_PATH="$P/lib/pkgconfig"
	export PKG_CONFIG_LIBDIR="$P/lib/pkgconfig" # (nothing from Homebrew)
	once freetype "$FREETYPE_COMMIT" build_freetype
	once sdl "$SDL_COMMIT" build_sdl
	once ttf "$TTF_COMMIT-$FREETYPE_COMMIT" build_ttf
	once x264 "$X264_COMMIT" build_x264
	once ffmpeg "$FFMPEG_COMMIT-$X264_COMMIT" build_ffmpeg
	once openssl "$OPENSSL_COMMIT" build_openssl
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
		sleep 10
	} | "$APP/Contents/MacOS/relios-airplay-receiver" --serve >/dev/null 2>receiver.log
) &
live_pid=$!
sleep 4
# (through script: dns-sd's output to a file is buffered and would be lost when it is stopped)
script -q "$LIVE/browse.txt" dns-sd -B _airplay._tcp local. >/dev/null 2>&1 &
browse_pid=$!
sleep 3
kill $browse_pid 2>/dev/null
pkill -f "dns-sd -B _airplay._tcp" 2>/dev/null
sleep 1
lsof -nP -iTCP:47000 -sTCP:LISTEN >"$LIVE/listen.txt" 2>&1
wait $live_pid
live=0
grep -q "Relios Mirror Sinama" "$LIVE/browse.txt" || { echo "Bonjour: not seen"; cat "$LIVE/browse.txt"; live=1; }
grep -q LISTEN "$LIVE/listen.txt" || { echo "TCP 47000: not listening"; live=1; }
echo "--- receiver log"
cat "$LIVE/receiver.log"
set -e
test $self = 0
test $recv = 0 && test -s "$WORK/selftest-key.pem"
echo "receiver: key made"
test $live = 0
echo "receiver: listening on TCP 47000 and seen through Bonjour"

step "Zip"
(cd "$OUT" && ditto -c -k --sequesterRsrc --keepParent "Relios Mirror.app" ReliosMirror-mac.zip)
ls -la "$OUT"
