#!/bin/bash
# Relios Mirror for macOS (Apple silicon): builds the program and packs it as one self-contained app,
# "Relios Mirror.app", zipped to dist-mac/ReliosMirror-mac.zip. Run on a Mac with Homebrew (the GitHub workflow does).
#
#   bash paketle-mac.sh
#
# What it is built from:
#  - SDL2 2.32.10 and SDL2_ttf 2.24.0, built here from fixed commits. (Homebrew's "sdl2" is sdl2-compat, which
#    loads SDL3 by name at run time: an app carrying it could not be sure to find its SDL3.)
#  - FFmpeg 9.0.2 (the version the Windows build has), built here from a fixed commit with only what the program
#    uses: the H.264 / HEVC / AAC decoders, Apple's VideoToolbox (decoding and the hardware H.264 encoder), x264,
#    AAC, PNG, the MP4 / MOV / MKV muxers.
#  - From Homebrew: x264, FreeType (with libpng), OpenSSL 3 (linked into the receiver: no OpenSSL file at run time),
#    and the build tools.
# Every library goes into the app (Contents/Frameworks); the build then checks that nothing points outside the
# app, and runs the program's and the receiver's self-tests with Homebrew and the built libraries out of reach.
# The app is signed ad hoc (no Apple Developer account): macOS asks once before opening it (see BENIOKU.txt).
set -euo pipefail
cd "$(dirname "$0")"
ROOT=$PWD
WORK=$ROOT/build-mac
DEPS=$WORK/deps
OUT=$ROOT/dist-mac
APP="$OUT/Relios Mirror.app"
export MACOSX_DEPLOYMENT_TARGET=14.0 # (Homebrew's libraries on the build machine are made for macOS 14 too)
JOBS=$(sysctl -n hw.ncpu)
BREW=$(brew --prefix)

SDL_COMMIT=5d249570393f7a37e037abf22cd6012a4cc56a71     # SDL release-2.32.10
TTF_COMMIT=2a891473eaf05ba1707a4b7913e6c4db7de7458a     # SDL_ttf release-2.24.0
FFMPEG_COMMIT=946fcce07b6dcd0331c8cc609192aeff5e1924f8  # FFmpeg n9.0.2

mkdir -p "$WORK/src" "$DEPS"
export PKG_CONFIG_PATH="$DEPS/lib/pkgconfig:$BREW/opt/x264/lib/pkgconfig:$BREW/opt/freetype/lib/pkgconfig:$BREW/opt/libpng/lib/pkgconfig"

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

step() { printf '\n=== %s\n' "$*"; }

if [ ! -f "$DEPS/.sdl-$SDL_COMMIT" ]; then
	step "SDL2 2.32.10"
	fetch SDL https://github.com/libsdl-org/SDL "$SDL_COMMIT"
	cmake -S "$WORK/src/SDL" -B "$WORK/sdl-build" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$DEPS" \
		-DCMAKE_OSX_ARCHITECTURES=arm64 -DSDL_SHARED=ON -DSDL_STATIC=OFF -DSDL_TEST=OFF -DSDL_TESTS=OFF >/dev/null
	cmake --build "$WORK/sdl-build" >/dev/null
	cmake --install "$WORK/sdl-build" >/dev/null
	touch "$DEPS/.sdl-$SDL_COMMIT"
fi

if [ ! -f "$DEPS/.ttf-$TTF_COMMIT" ]; then
	step "SDL2_ttf 2.24.0 (Homebrew's FreeType, without HarfBuzz)"
	fetch SDL_ttf https://github.com/libsdl-org/SDL_ttf "$TTF_COMMIT"
	cmake -S "$WORK/src/SDL_ttf" -B "$WORK/ttf-build" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$DEPS" \
		-DCMAKE_PREFIX_PATH="$DEPS;$BREW/opt/freetype;$BREW/opt/libpng" -DCMAKE_OSX_ARCHITECTURES=arm64 \
		-DBUILD_SHARED_LIBS=ON -DSDL2TTF_VENDORED=OFF -DSDL2TTF_HARFBUZZ=OFF -DSDL2TTF_SAMPLES=OFF >/dev/null
	cmake --build "$WORK/ttf-build" >/dev/null
	cmake --install "$WORK/ttf-build" >/dev/null
	touch "$DEPS/.ttf-$TTF_COMMIT"
fi

if [ ! -f "$DEPS/.ffmpeg-$FFMPEG_COMMIT" ]; then
	step "FFmpeg 9.0.2 (only what the program uses)"
	fetch FFmpeg https://github.com/FFmpeg/FFmpeg "$FFMPEG_COMMIT"
	(
		cd "$WORK/src/FFmpeg"
		./configure --prefix="$DEPS" --arch=arm64 --cc=clang --enable-shared --disable-static \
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
			--enable-bsfs >"$WORK/ffmpeg-configure.log" || { tail -40 "$WORK/ffmpeg-configure.log"; exit 1; }
		make -j"$JOBS" >/dev/null
		make install >/dev/null
	)
	touch "$DEPS/.ffmpeg-$FFMPEG_COMMIT"
fi

step "Relios Mirror"
cmake -S "$ROOT" -B "$WORK/app" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
	-DCMAKE_PREFIX_PATH="$DEPS" -DOPENSSL_ROOT_DIR="$BREW/opt/openssl@3" >/dev/null
cmake --build "$WORK/app"

step "The app"
VERSION=$(sed -n 's/^#define APP_VERSION "\([0-9][0-9.]*\)".*$/\1/p' viewer/version.h | head -1)
test -n "$VERSION"
rm -rf "$OUT"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$WORK/app/bin/ReliosMirror" "$WORK/app/bin/relios-airplay-receiver" "$APP/Contents/MacOS/"
cp assets/logo.bmp "$APP/Contents/Resources/"
cp BENIOKU.txt LICENSE "$APP/Contents/Resources/"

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

# every library the two programs need goes into the app, and they are told to look for them there
dylibbundler -of -b -cd -x "$APP/Contents/MacOS/ReliosMirror" -x "$APP/Contents/MacOS/relios-airplay-receiver" \
	-d "$APP/Contents/Frameworks/" -p @executable_path/../Frameworks/ -s "$DEPS/lib" >/dev/null

# (the build left run paths to its own folders in the programs: they would point outside the app)
for f in "$APP/Contents/MacOS/"* "$APP/Contents/Frameworks/"*; do
	otool -l "$f" | awk '/cmd LC_RPATH/{r=1} r && /path /{print $2; r=0}' | while read -r rp; do
		case "$rp" in
		/*) install_name_tool -delete_rpath "$rp" "$f" ;;
		esac
	done
done
# (the programs look for their libraries in the app's Frameworks folder)
for f in "$APP/Contents/MacOS/ReliosMirror" "$APP/Contents/MacOS/relios-airplay-receiver"; do
	otool -l "$f" | grep -q "path @executable_path/../Frameworks" || install_name_tool -add_rpath @executable_path/../Frameworks/ "$f"
done

step "Checks: nothing points outside the app"
bad=0
for f in "$APP/Contents/MacOS/"* "$APP/Contents/Frameworks/"*; do
	# (the first line of otool -L is the file itself)
	while read -r dep _; do
		case "$dep" in
		/System/* | /usr/lib/* | @executable_path/* | @loader_path/* | @rpath/*) ;;
		*)
			echo "outside the app: $(basename "$f") -> $dep"
			bad=1
			;;
		esac
	done < <(otool -L "$f" | tail -n +2)
	if otool -l "$f" | grep -A2 LC_RPATH | grep -q "path /"; then
		echo "an absolute run path in $(basename "$f")"
		otool -l "$f" | grep -A2 LC_RPATH
		bad=1
	fi
done
test $bad = 0
ls -la "$APP/Contents/Frameworks/"

step "Signing (ad hoc)"
for f in "$APP/Contents/Frameworks/"*; do codesign --force --sign - --timestamp=none "$f"; done
codesign --force --sign - --timestamp=none "$APP/Contents/MacOS/relios-airplay-receiver"
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

step "Checks: the self-tests, with Homebrew and the built libraries out of reach"
HIDDEN="$WORK/deps-hidden"
mv "$DEPS" "$HIDDEN"
for d in x264 freetype libpng openssl@3; do
	p=$(cd "$BREW/opt/$d" && pwd -P)
	sudo mv "$p" "$p.hidden" && echo "$p" >>"$WORK/hidden.txt" || true
done
set +e
"$APP/Contents/MacOS/ReliosMirror" --selftest
self=$?
"$APP/Contents/MacOS/relios-airplay-receiver" --make-key "$WORK/selftest-key.pem"
recv=$?
# the receiver for a few seconds: it must listen on its port and be seen through Bonjour
LIVE="$WORK/live"
rm -rf "$LIVE"
mkdir -p "$LIVE"
cp "$WORK/selftest-key.pem" "$LIVE/receiver-key.pem"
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
dns-sd -B _airplay._tcp local. >"$LIVE/browse.txt" 2>&1 &
browse_pid=$!
sleep 3
kill $browse_pid 2>/dev/null
lsof -nP -iTCP:47000 -sTCP:LISTEN >"$LIVE/listen.txt" 2>&1
wait $live_pid
live=0
grep -q "Relios Mirror Sinama" "$LIVE/browse.txt" || { echo "Bonjour: not seen"; cat "$LIVE/browse.txt"; live=1; }
grep -q LISTEN "$LIVE/listen.txt" || { echo "TCP 47000: not listening"; live=1; }
echo "--- receiver log"
cat "$LIVE/receiver.log"
set -e
while read -r p; do sudo mv "$p.hidden" "$p"; done <"$WORK/hidden.txt"
rm -f "$WORK/hidden.txt"
mv "$HIDDEN" "$DEPS"
test $self = 0
test $recv = 0 && test -s "$WORK/selftest-key.pem"
echo "receiver: key made"
test $live = 0
echo "receiver: listening on TCP 47000 and seen through Bonjour"

step "Zip"
(cd "$OUT" && ditto -c -k --sequesterRsrc --keepParent "Relios Mirror.app" ReliosMirror-mac.zip)
ls -la "$OUT"
