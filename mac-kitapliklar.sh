# Relios Mirror for macOS: the libraries the program links in, built from fixed commits for arm64 and x86_64 into
# build-mac/deps-<processor>. Sourced by paketle-mac.sh (which sets WORK, ARCHS, HOST_ARCH, JOBS, step).
export MACOSX_DEPLOYMENT_TARGET=13.0 # (the oldest macOS the app opens on)

# The GitHub workflow keeps what this builds in its cache under this file's fingerprint: a change here (a commit,
# an option) builds them anew; a change to paketle-mac.sh does not.

SDL_COMMIT=5d249570393f7a37e037abf22cd6012a4cc56a71      # SDL release-2.32.10
TTF_COMMIT=2a891473eaf05ba1707a4b7913e6c4db7de7458a      # SDL_ttf release-2.24.0
FREETYPE_COMMIT=0a0221a1347e2f1e07c395263540026e9a0aa7c7 # FreeType VER-2-14-3
X264_COMMIT=31e19f92f00c7003fa115047ce50978bc98c3a0d     # x264 stable (GitHub mirror of VideoLAN's)
FFMPEG_COMMIT=946fcce07b6dcd0331c8cc609192aeff5e1924f8   # FFmpeg n9.0.2
OPENSSL_COMMIT=45e844fa2a14ec92d146bd8f5778ac130b6625fb  # OpenSSL openssl-3.5.9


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

# SDL waits, the window frozen, until macOS's full-screen animation (a Space) has ended; where it never ends (seen on
# macOS 26 in a virtual machine; reported on real Macs too) it waited 3 x 10000 rounds of at least 1 ms: half a
# minute to two minutes. Here: 2000 rounds (2-8 s), once. A real animation takes under a second.
SDL_PATCH=fullscreen-wait-1
patch_sdl() {
	local f="$WORK/src/SDL/src/video/cocoa/SDL_cocoawindow.m"
	git -C "$WORK/src/SDL" checkout -q -- src/video/cocoa/SDL_cocoawindow.m
	perl -0pi -e 's/const int limit = 10000;/const int limit = 2000; \/* RELIOS: was 10000 *\//;
		s/(Should we assert\? \*\/\n(\s*))break;/$1attempt = maxattempts; \/* RELIOS: not waited for again *\/\n$2break;/;
		s/if \(!\[data\.listener setFullscreenSpace:\(state \? YES : NO\)\]\)\n(\s*)break; \/\* \?\?\? \*\//if (attempt >= maxattempts || ![data.listener setFullscreenSpace:(state ? YES : NO)]) \/* RELIOS: attempt *\/\n$1break; \/* ??? *\//' "$f"
	test "$(grep -c RELIOS "$f")" = 3 || { echo "SDL: the full-screen patch did not apply"; return 1; }
}

build_sdl() {
	rm -rf "$B/sdl"
	patch_sdl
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

# the libraries, for both processors
build_libraries() {
	for ARCH in $ARCHS; do
		P=$WORK/deps-$ARCH
		B=$WORK/build-$ARCH
		mkdir -p "$P" "$B"
		export PKG_CONFIG_PATH="$P/lib/pkgconfig"
		export PKG_CONFIG_LIBDIR="$P/lib/pkgconfig" # (nothing from Homebrew)
		once freetype "$FREETYPE_COMMIT" build_freetype
		once sdl "$SDL_COMMIT-$SDL_PATCH" build_sdl
		once ttf "$TTF_COMMIT-$FREETYPE_COMMIT" build_ttf
		once x264 "$X264_COMMIT" build_x264
		once ffmpeg "$FFMPEG_COMMIT-$X264_COMMIT" build_ffmpeg
		once openssl "$OPENSSL_COMMIT" build_openssl
	done
}
