#!/bin/bash
# Relios Mirror for macOS: every check that runs without an iPad, on a Mac, of the app as released
# (dist-mac/Relios Mirror.app from paketle-mac.sh) and of the same code built with AddressSanitizer + UBSan.
#
#   bash tests/mac_checks.sh "<Relios Mirror.app>"
#
# 1. the app: universal (arm64 + x86_64), needs nothing but macOS, signed, its Info.plist (local network use)
# 2. the program's self-test (fonts, decoders, encoders, Apple's VideoToolbox)
# 3. the whole program at work (tests/app_checks.sh): four test runs with a stand-in receiver that sends a known
#    picture and sound (H.264 landscape and portrait, H.265; Apple's decoder and the processor; Apple's encoder and
#    x264; MP4, MKV, MOV; recording, screenshots, full screen, window sizes, settings), and the real receiver, which
#    must listen and be seen through Bonjour as an iPad sees it (tests/mac_bonjour_check.c)
# 4. the receiver's own tests (pairing, refusals, security, fuzzing over the network) on its macOS port, 47000
# 5. 3 and 4 again, built with AddressSanitizer + UBSan (needs build-mac/deps-<this processor> from paketle-mac.sh)
# Needs: ffmpeg/ffprobe with libx264 and libx265, python3 with "cryptography", cmake, ninja, pkg-config.
set -u
APP=$1
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=${WORK:-/tmp/relios-mac-checks}
HOST=$(uname -m)
mkdir -p "$WORK"
failed=()
section() { printf '\n######## %s\n' "$*"; }
result() { # <name> <exit code>
	if [ "$2" = 0 ]; then echo ">>> $1: passed"; else
		echo ">>> $1: FAILED"
		failed+=("$1")
	fi
}

section "1. The app"
bad=0
for exe in ReliosMirror relios-airplay-receiver; do
	archs=$(lipo -archs "$APP/Contents/MacOS/$exe" 2>/dev/null)
	echo "$exe: $archs"
	case " $archs " in *" arm64 "*) ;; *) echo "FAIL $exe has no arm64 (Apple silicon) part"; bad=1 ;; esac
	case " $archs " in *" x86_64 "*) ;; *) echo "FAIL $exe has no x86_64 (Intel) part"; bad=1 ;; esac
	for a in arm64 x86_64; do
		outside=$(otool -arch "$a" -L "$APP/Contents/MacOS/$exe" | tail -n +2 | awk '{print $1}' |
			grep -vE '^(/System/Library/|/usr/lib/)' || true)
		[ -n "$outside" ] && echo "FAIL $exe ($a) needs: $outside" && bad=1
	done
done
codesign --verify --deep --strict "$APP" && echo "ok   signed (ad hoc), the signature holds" || { echo "FAIL the signature"; bad=1; }
for key in NSLocalNetworkUsageDescription CFBundleExecutable LSMinimumSystemVersion CFBundleShortVersionString; do
	value=$(plutil -extract "$key" raw "$APP/Contents/Info.plist" 2>/dev/null)
	[ -n "$value" ] && echo "ok   $key = $value" || { echo "FAIL Info.plist has no $key"; bad=1; }
done
plutil -extract NSBonjourServices json -o - "$APP/Contents/Info.plist" | grep -q '_airplay._tcp' &&
	echo "ok   NSBonjourServices has _airplay._tcp" || { echo "FAIL NSBonjourServices"; bad=1; }
[ -f "$APP/Contents/Resources/app.icns" ] && [ -f "$APP/Contents/Resources/logo.bmp" ] &&
	echo "ok   icon and logo" || { echo "FAIL icon or logo missing"; bad=1; }
# the folder dialog's AppleScript (viewer/main.c, folder_dialog; the dialog itself waits for a person): it compiles,
# and its "activate" runs
if osacompile -o "$WORK/folder.scpt" -e 'activate' -e 'POSIX path of (choose folder with prompt "Kayıtların ve ekran görüntülerinin kaydedileceği klasörü seçin")' >"$WORK/osacompile.txt" 2>&1 &&
	[ "$(osascript -e 'activate' -e 'return "ok"' 2>>"$WORK/osacompile.txt")" = ok ]; then
	echo "ok   the folder dialog's AppleScript compiles, and its \"activate\" runs"
else
	echo "FAIL the folder dialog's AppleScript:"
	cat "$WORK/osacompile.txt"
	bad=1
fi
result "the app" $bad

section "2. The program's self-test ($HOST)"
"$APP/Contents/MacOS/ReliosMirror" --selftest
result "self-test" $?

section "3. The whole program at work (as released, $HOST)"
clang -O1 -Wall -Wextra "$ROOT/tests/mac_bonjour_check.c" -o "$WORK/mac_bonjour_check"
BONJOUR_CHECK=$WORK/mac_bonjour_check bash "$ROOT/tests/app_checks.sh" "$APP/Contents/MacOS/ReliosMirror" \
	"$APP/Contents/MacOS/relios-airplay-receiver" "$WORK/release"
result "the program at work (as released)" $?

section "4. The receiver's own tests (as released, port 47000)"
RECV="$APP/Contents/MacOS/relios-airplay-receiver"
python3 "$ROOT/tests/receiver_test.py" "$RECV" "$WORK/receiver" >"$WORK/receiver_test.txt" 2>&1
code=$?
grep -E "^(FAIL|[0-9]+ failure)" "$WORK/receiver_test.txt"
result "receiver_test.py" $code
python3 "$ROOT/tests/receiver_security_test.py" "$RECV" "$WORK/receiver" >"$WORK/receiver_security_test.txt" 2>&1
code=$?
grep -E "^(FAIL|[0-9]+ failure)" "$WORK/receiver_security_test.txt"
result "receiver_security_test.py" $code
python3 "$ROOT/tests/receiver_live_fuzz.py" "$RECV" "$WORK/receiver" 30 >"$WORK/receiver_live_fuzz.txt" 2>&1
code=$?
tail -3 "$WORK/receiver_live_fuzz.txt"
result "receiver_live_fuzz.py (30 s)" $code

section "5. The same, built with AddressSanitizer + UBSan ($HOST)"
DEPS=$ROOT/build-mac/deps-$HOST
if [ ! -d "$DEPS/lib" ]; then
	echo "(no $DEPS: run paketle-mac.sh first) skipped"
	failed+=("sanitizer build (no libraries)")
else
	SAN="-fsanitize=address,undefined -fno-omit-frame-pointer -g -O1"
	PKG_CONFIG_PATH="$DEPS/lib/pkgconfig" PKG_CONFIG_LIBDIR="$DEPS/lib/pkgconfig" \
		cmake -S "$ROOT" -B "$WORK/asan" -G Ninja -DCMAKE_BUILD_TYPE=Debug -DCMAKE_OSX_ARCHITECTURES="$HOST" \
		-DCMAKE_PREFIX_PATH="$DEPS" -DOPENSSL_ROOT_DIR="$DEPS" -DOPENSSL_USE_STATIC_LIBS=TRUE \
		-DCMAKE_C_FLAGS="$SAN" -DCMAKE_EXE_LINKER_FLAGS="-fsanitize=address,undefined" >"$WORK/asan-cmake.txt" 2>&1 &&
		PKG_CONFIG_PATH="$DEPS/lib/pkgconfig" PKG_CONFIG_LIBDIR="$DEPS/lib/pkgconfig" \
			cmake --build "$WORK/asan" >"$WORK/asan-build.txt" 2>&1
	code=$?
	if [ $code != 0 ]; then
		tail -40 "$WORK/asan-cmake.txt" "$WORK/asan-build.txt"
		result "sanitizer build" $code
	else
		export ASAN_OPTIONS=detect_leaks=0:halt_on_error=1:abort_on_error=0:print_summary=1
		export UBSAN_OPTIONS=print_stacktrace=1
		# (timing only warned about: this build is many times slower, and GitHub's Macs are small virtual machines)
		RELAXED_TIMING=1 BONJOUR_CHECK=$WORK/mac_bonjour_check bash "$ROOT/tests/app_checks.sh" \
			"$WORK/asan/bin/ReliosMirror" "$WORK/asan/bin/relios-airplay-receiver" "$WORK/asan-run"
		result "the program at work (AddressSanitizer + UBSan)" $?
		ARECV=$WORK/asan/bin/relios-airplay-receiver
		for t in receiver_test receiver_security_test; do
			python3 "$ROOT/tests/$t.py" "$ARECV" "$WORK/asan-receiver" >"$WORK/asan-$t.txt" 2>&1
			code=$?
			grep -E "^(FAIL|[0-9]+ failure)" "$WORK/asan-$t.txt"
			if grep -qE "ERROR: AddressSanitizer|runtime error:" "$WORK/asan-$t.txt" "$WORK/asan-receiver/"*.txt 2>/dev/null; then
				grep -hE -A20 "ERROR: AddressSanitizer|runtime error:" "$WORK/asan-$t.txt" "$WORK/asan-receiver/"*.txt | head -40
				code=1
			fi
			result "$t.py (AddressSanitizer + UBSan)" $code
		done
		python3 "$ROOT/tests/receiver_live_fuzz.py" "$ARECV" "$WORK/asan-receiver" 60 >"$WORK/asan-fuzz.txt" 2>&1
		code=$?
		tail -3 "$WORK/asan-fuzz.txt"
		result "receiver_live_fuzz.py, 60 s (AddressSanitizer + UBSan)" $code
	fi
fi

section "Summary"
if [ ${#failed[@]} = 0 ]; then
	echo "all macOS checks passed ($HOST)"
	exit 0
fi
printf 'FAILED: %s\n' "${failed[@]}"
exit 1
