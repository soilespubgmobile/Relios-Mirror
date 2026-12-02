#!/bin/bash
# Relios Mirror, the whole program at work without an iPad (macOS and Linux): the program's test run
# (ReliosMirror --test, see main.c) with tests/fake_receiver.py in place of the receiver, which sends it a known
# picture and sound as an iPad would; then the program with the real receiver, which must listen (and, on macOS, be
# seen through Bonjour as an iPad sees it).
#
#   bash tests/app_checks.sh <ReliosMirror> <relios-airplay-receiver> <work folder>
#
# Needs ffmpeg and ffprobe (the test pictures and sound are made with them; the recordings are read with them) and
# python3. On Linux without a screen: SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy.
# Each case: the program's exit code, its log (no error lines), the recording (codec, size, length, sound, a moving
# picture) and the screenshots (size, not blank). Exits 1 if any check failed. Sanitizer reports in the program's
# output fail the case too.
set -u
# (absolute: the program works in its test folder)
abs() { (cd "$(dirname "$1")" && printf '%s/%s\n' "$(pwd)" "$(basename "$1")"); }
APPEXE=$(abs "$1")
RECV=$(abs "$2")
mkdir -p "$3"
WORK=$(cd "$3" && pwd)
ROOT=$(cd "$(dirname "$0")/.." && pwd)
FAKE=$ROOT/tests/fake_receiver.py
MEDIA=$WORK/media
mkdir -p "$MEDIA"
chmod +x "$FAKE"
failures=0
warnings=0
ok() { echo "ok   $*"; }
fail() {
	echo "FAIL $*"
	failures=$((failures + 1))
}
warn() {
	echo "warn $*"
	warnings=$((warnings + 1))
}
# a check of timing (the recording's length, the sound's end, a still picture): with RELAXED_TIMING=1 (a build that
# runs many times slower, e.g. with AddressSanitizer on a small virtual Mac, cannot keep up with the pictures) only
# a warning; its own checks (memory, undefined behaviour, the rest) stay as they are
timing() {
	if [ "${RELAXED_TIMING:-0}" = 1 ]; then warn "$* (timing, not judged in this build)"; else fail "$*"; fi
}

# ---- the test pictures and sound (moving test patterns, a tone in each ear; no B-frames, as an iPad sends)
make_media() {
	[ -s "$MEDIA/land.h264" ] && [ -s "$MEDIA/port.h264" ] && [ -s "$MEDIA/land.h265" ] && [ -s "$MEDIA/tone.aac" ] && return 0
	ffmpeg -v error -y -f lavfi -i testsrc2=size=1920x1080:rate=30 -t 4 -c:v libx264 -preset veryfast -bf 0 -g 30 \
		-pix_fmt yuv420p -x264-params aud=1:repeat-headers=1 -f h264 "$MEDIA/land.h264" &&
		ffmpeg -v error -y -f lavfi -i testsrc2=size=1668x2420:rate=60 -t 3 -c:v libx264 -preset veryfast -bf 0 -g 60 \
			-pix_fmt yuv420p -x264-params aud=1:repeat-headers=1 -f h264 "$MEDIA/port.h264" &&
		ffmpeg -v error -y -f lavfi -i testsrc2=size=1920x1080:rate=30 -t 4 -c:v libx265 -preset veryfast -pix_fmt yuv420p \
			-x265-params aud=1:repeat-headers=1:bframes=0:keyint=30:log-level=error -f hevc "$MEDIA/land.h265" &&
		ffmpeg -v error -y -f lavfi -i sine=frequency=440:sample_rate=44100 -f lavfi -i sine=frequency=660:sample_rate=44100 \
			-filter_complex "[0][1]amerge=inputs=2" -t 4 -c:a aac -b:a 128k -f adts "$MEDIA/tone.aac"
}

if ! make_media; then
	fail "the test pictures and sound could not be made (ffmpeg with libx264 and libx265 is needed)"
	exit 1
fi
ok "test pictures and sound made"

# what in the program's log counts as an error (lines expected in a test run are let through below)
LOG_ERRORS='failed|could not|did not|error|unexpected|oversized|no picture|NO PICTURE|not open|missing'

# ---- a program that does not end by itself in time is stuck: its threads' stacks are shown (macOS: sample;
# elsewhere gdb, where there is one), then it is stopped. waits <pid> <seconds> <folder>; its exit code after.
waits() {
	local pid=$1 limit=$2 dir=$3 n=0
	while kill -0 "$pid" 2>/dev/null && [ $n -lt $((limit * 5)) ]; do
		sleep 0.2
		n=$((n + 1))
	done
	if kill -0 "$pid" 2>/dev/null; then
		echo "     STUCK: still running after $limit s; its threads:"
		if command -v sample >/dev/null 2>&1; then
			sample "$pid" 2 -file "$dir/stuck.txt" >/dev/null 2>&1
		elif command -v gdb >/dev/null 2>&1; then
			gdb -batch -p "$pid" -ex "thread apply all bt" >"$dir/stuck.txt" 2>&1
		fi
		grep -vE "^\s*$" "$dir/stuck.txt" 2>/dev/null | head -150 | sed 's/^/       /'
		kill -ABRT "$pid" 2>/dev/null
		sleep 3
		kill -KILL "$pid" 2>/dev/null
	fi
	wait "$pid"
}

# ---- one test run with the stand-in receiver
# case <name> <codec h264|h265> <WxH> <fps> <video> <recording WxH> <recording extension> <settings lines...>
run_case() {
	local name=$1 codec=$2 size=$3 fps=$4 video=$5 rec_size=$6 ext=$7
	shift 7
	local dir=$WORK/$name
	rm -rf "$dir"
	mkdir -p "$dir/videos"
	{
		echo "surum=5" # (the settings' version: without it they count as old ones and are brought forward)
		for line in "$@"; do echo "$line"; done
		echo "kayit_klasoru=$dir/videos"
	} >"$dir/ayarlar.txt"
	echo
	echo "=== $name: $codec $size @ $fps, settings: $*"
	local started=$SECONDS
	FAKE_VIDEO=$video FAKE_CODEC=$codec FAKE_SIZE=$size FAKE_FPS=$fps FAKE_AUDIO=$MEDIA/tone.aac FAKE_LOG=$dir/fake.log \
		FAKE_LOCALNET=${CASE_LOCALNET:-0} FAKE_AUDIO_HOLD=${CASE_HOLD:-} FAKE_AUDIO_GAP=${CASE_GAP:-} \
		"$APPEXE" --test "$dir" "$FAKE" >"$dir/output.txt" 2>&1 &
	waits $! 300 "$dir"
	local code=$?
	local took=$((SECONDS - started))
	echo "     (the run took $took s)"
	if [ $took -gt 40 ]; then
		# (about 12 s where all is well: what took the time)
		echo "     slow: the test run's steps, as the program logged them:"
		grep -E "test: |the first picture|recording (started|closed)" "$dir/log.txt" 2>/dev/null | head -40 | sed 's/^/       /'
	fi
	local log=$dir/log.txt
	if [ "$code" = 0 ]; then ok "$name: the program ended well (exit 0)"; else fail "$name: exit code $code"; fi
	if grep -qE "ERROR: AddressSanitizer|runtime error:|ERROR: LeakSanitizer|SUMMARY: (Address|Undefined)" "$dir/output.txt"; then
		fail "$name: a sanitizer report:"
		grep -E -A30 "ERROR: AddressSanitizer|runtime error:" "$dir/output.txt" | head -60
	fi
	if [ ! -s "$log" ]; then
		fail "$name: no log.txt"
		tail -20 "$dir/output.txt"
		return
	fi
	local want_codec=H.264
	[ "$codec" = h265 ] && want_codec=H.265
	grep -q "test: first picture" "$log" && ok "$name: $(grep -o 'test: first picture.*' "$log")" ||
		fail "$name: no picture was shown"
	grep -q "video: $want_codec, picture $size" "$log" && ok "$name: the video format was taken ($want_codec $size)" ||
		fail "$name: no \"video: $want_codec, picture $size\" in the log"
	grep -q "audio decoder: aac (AAC-LC)" "$log" && ok "$name: the sound was decoded (AAC-LC)" ||
		fail "$name: the sound was not decoded"
	if grep -q "sound output:" "$log"; then
		ok "$name: $(grep -o 'sound output:.*' "$log" | head -1)"
	elif grep -q "no sound output" "$log"; then
		warn "$name: no sound output on this computer ($(grep -o 'no sound output.*' "$log" | head -1))"
	else
		fail "$name: the sound was neither played nor refused"
	fi
	grep -q "test: done (the picture is still shown)" "$log" && ok "$name: every step of the test run was done" ||
		fail "$name: the test run did not end as it should"
	grep -oE "video decoder:.*" "$log" | head -1 | sed 's/^/     /'
	local where
	where=$(grep -oE "the first picture: .*" "$log" | head -1)
	if [ -z "$where" ]; then
		fail "$name: no picture was decoded"
	elif echo "$*" | grep -q "gpu_cozme=1" && [ "$(uname)" = Darwin ] && ! echo "$where" | grep -q "graphics card"; then
		warn "$name: $where (Apple's decoder was asked for, but not used on this computer)"
	else
		ok "$name: $where"
	fi
	# error lines in the log (the sound line above is judged on its own; an encoder of a graphics card this computer
	# does not have, tried before the next one, is not an error)
	grep -E "recording: the encoder .* did not open" "$log" | sed 's/^/     (tried first) /'
	local bad
	bad=$(grep -iE "$LOG_ERRORS" "$log" | grep -vE "no sound output|test: |strict protection|recording: the encoder .* did not open" || true)
	if [ -n "$bad" ]; then
		fail "$name: error lines in the log:"
		echo "$bad" | head -20
	else
		ok "$name: no error lines in the log"
	fi
	if [ "${CASE_LOCALNET:-0}" = 1 ]; then
		# (what the macOS receiver says while the local network permission is not given, then once it is)
		grep -q "macOS asks for local network access" "$log" &&
			grep -q "macOS has not allowed local network access" "$log" &&
			grep -q "macOS allowed local network access" "$log" &&
			ok "$name: the local network permission's \"asked\", \"not given\" and \"given\" were taken" ||
			fail "$name: the local network permission's messages were not taken"
	fi

	# the recording
	local files n
	files=$(ls "$dir/videos/"*."$ext" 2>/dev/null || true)
	n=$(printf '%s\n' "$files" | grep -c . || true)
	if [ "$n" != 1 ]; then
		fail "$name: $n recordings (.$ext), not 1"
		ls -la "$dir/videos"
	else
		local file=$files
		grep -o "recording started:.*" "$log" | head -1 | sed 's/^/     /'
		local v a dur
		v=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height -of csv=p=0 "$file")
		a=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name,channels -of csv=p=0 "$file")
		dur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$file")
		local rw=${rec_size%x*} rh=${rec_size#*x}
		[ "$v" = "h264,$rw,$rh" ] && ok "$name: recording: H.264 ${rw}x$rh" || fail "$name: recording's picture: \"$v\" (expected h264,$rw,$rh)"
		[ "$a" = "aac,2" ] && ok "$name: recording: AAC stereo sound" || fail "$name: recording's sound: \"$a\" (expected aac,2)"
		# (as long as it was on: 8.2 s by the test's script; by the program's log, in whole seconds, should the window
		# thread have been held up, e.g. by macOS's full-screen animation)
		local on off was_on
		on=$(grep -m1 "test: recording on" "$log" | cut -c1-8)
		off=$(grep -m1 "test: recording off" "$log" | cut -c1-8)
		was_on=$(python3 -c "import sys
def s(t): h, m, x = (int(v) for v in t.split(':')); return h * 3600 + m * 60 + x
print((s(sys.argv[2]) - s(sys.argv[1])) % 86400)" "$on" "$off" 2>/dev/null || echo 8)
		if python3 -c "import sys; d, w = float(sys.argv[1]), float(sys.argv[2]); sys.exit(0 if d > 3 and abs(d - w) <= 1.6 else 1)" \
			"${dur:-0}" "$was_on" 2>/dev/null; then
			ok "$name: recording: $dur s (on for about $was_on s)"
		else
			timing "$name: recording: $dur s (on for about $was_on s)"
		fi
		# the sound ends with the picture (it was not pushed later by sound that came late, nor cut short)
		local vend aend
		vend=$(ffprobe -v error -select_streams v:0 -show_entries packet=pts_time -of csv=p=0 "$file" | cut -d, -f1 | sort -g | tail -1)
		aend=$(ffprobe -v error -select_streams a:0 -show_entries packet=pts_time -of csv=p=0 "$file" | cut -d, -f1 | sort -g | tail -1)
		if python3 -c "import sys; sys.exit(0 if abs(float(sys.argv[1]) - float(sys.argv[2])) < 0.5 else 1)" \
			"${vend:-0}" "${aend:-99}" 2>/dev/null; then
			ok "$name: recording: the sound ends with the picture (${aend} s / ${vend} s)${CASE_HOLD:+, after sound that came late}${CASE_GAP:+, after a pause in the sound}"
		else
			timing "$name: recording: the sound ends at ${aend} s, the picture at ${vend} s"
			# (where the sound or the picture jumps: gaps over 0.1 s between packets)
			for stream in a v; do
				ffprobe -v error -select_streams $stream:0 -show_entries packet=pts_time -of csv=p=0 "$file" | cut -d, -f1 | sort -g |
					awk -v s=$stream 'NR==1{printf "       %s: first %s", s, $1} NR>1 && $1-p>0.1{printf ", gap %.2f s at %s", $1-p, p} {p=$1; n++} END{printf ", last %s, %d packets\n", p, n}'
			done
			grep -E "recording: the sound|recording: sound|recording (started|closed)|test: recording" "$log" | sed 's/^/       /'
		fi
		# a frozen picture for more than 1.5 s means pictures were lost on the way (the pattern moves all the time)
		local frozen
		frozen=$(ffmpeg -v info -i "$file" -map 0:v:0 -vf freezedetect=n=0.0005:d=1.5 -f null - 2>&1 | grep -c "freeze_start" || true)
		[ "$frozen" = 0 ] && ok "$name: recording: the picture moves throughout" || timing "$name: recording: the picture stood still $frozen time(s) for 1.5 s or more"
		local decode_errors
		decode_errors=$(ffmpeg -v error -i "$file" -f null - 2>&1 | head -5)
		[ -z "$decode_errors" ] && ok "$name: recording: decodes without errors" || fail "$name: recording: decoding errors: $decode_errors"
	fi

	# the screenshots
	local shots
	shots=$(ls "$dir/videos/"*.png 2>/dev/null | grep -c . || true)
	[ "$shots" = 2 ] && ok "$name: 2 screenshots" || fail "$name: $shots screenshots, not 2"
	for shot in "$dir/videos/"*.png; do
		[ -f "$shot" ] || continue
		local wh stats ymin ymax
		wh=$(ffprobe -v error -show_entries stream=width,height -of csv=p=0:s=x "$shot")
		stats=$(ffmpeg -v error -i "$shot" -vf signalstats,metadata=print:file=- -f null - 2>/dev/null)
		ymin=$(echo "$stats" | sed -n 's/.*YMIN=\([0-9.]*\).*/\1/p' | head -1)
		ymax=$(echo "$stats" | sed -n 's/.*YMAX=\([0-9.]*\).*/\1/p' | head -1)
		if [ "$wh" = "$size" ] && [ -n "$ymin" ] && [ -n "$ymax" ] && [ "${ymax%.*}" -gt $((${ymin%.*} + 100)) ]; then
			ok "$name: screenshot $(basename "$shot"): $wh, has a picture (Y $ymin..$ymax)"
		else
			fail "$name: screenshot $(basename "$shot"): $wh (expected $size), Y ${ymin:-?}..${ymax:-?}"
		fi
	done
	grep -q "ended:" "$dir/fake.log" && echo "     stand-in receiver: $(grep -o 'ended:.*' "$dir/fake.log")"
}

# ---- the cases (each about 12 s)
CASE_HOLD=3:1.5 run_case land-h264 h264 1920x1080 30 "$MEDIA/land.h264" 1920x1080 mp4 \
	gpu_cozme=1 kayit_gpu=1 kayit_bicim=0 kayit_cozunurluk=0
CASE_GAP=4:1 run_case port-h264 h264 1668x2420 60 "$MEDIA/port.h264" 1080x1566 mkv \
	gpu_cozme=0 kayit_gpu=0 kayit_bicim=2 kayit_cozunurluk=1080
run_case land-h265 h265 1920x1080 30 "$MEDIA/land.h265" 1280x720 mov \
	gpu_cozme=1 kayit_gpu=0 kayit_bicim=1 kayit_cozunurluk=720
CASE_LOCALNET=1 run_case land-h264-cpu h264 1920x1080 30 "$MEDIA/land.h264" 1920x1080 mp4 \
	gpu_cozme=0 kayit_gpu=1 kayit_bicim=0 kayit_cozunurluk=0 sessiz=1

# ---- the program with the real receiver: it must listen; on macOS also be seen through Bonjour
echo
echo "=== real receiver"
dir=$WORK/real
rm -rf "$dir"
mkdir -p "$dir/videos"
printf 'surum=5\nkayit_klasoru=%s\n' "$dir/videos" >"$dir/ayarlar.txt"
RELIOS_TEST_LISTEN=12 "$APPEXE" --test "$dir" "$RECV" >"$dir/output.txt" 2>&1 &
app_pid=$!
for i in $(seq 1 100); do
	grep -q "receiver listening" "$dir/log.txt" 2>/dev/null && break
	sleep 0.2
done
bonjour=
if [ "$(uname)" = Darwin ] && [ -n "${BONJOUR_CHECK:-}" ]; then
	sleep 1
	"$BONJOUR_CHECK" "Relios Mirror" 47000 6 >"$dir/bonjour.txt" 2>&1
	bonjour=$?
	sed 's/^/     /' "$dir/bonjour.txt"
fi
waits $app_pid 120 "$dir"
code=$?
log=$dir/log.txt
if [ "$(uname)" = Darwin ]; then
	echo "     the receiver's lines and the local network permission in the log:"
	grep -E "receiver: |local network" "$log" | sed 's/^/       /' | head -40
	# macOS 15 and later ask the user before a program in an app may use the local network (Bonjour too); on a
	# computer where no one answers that alert, the announcement waits: not this program's fault, not checkable
	localnet_asked=
	grep -qE "macOS (asks for|has not allowed) local network access" "$log" && localnet_asked=1
	if [ -n "$bonjour" ]; then
		case $bonjour in
		0) ok "real receiver: seen through Bonjour as an iPad sees it (name, port 47000, TXT records)" ;;
		2) warn "real receiver: Bonjour does not work on this computer (its own control service not seen): not checked" ;;
		*) if [ -n "$localnet_asked" ]; then
			warn "real receiver: not seen through Bonjour: macOS waits for someone to allow local network access"
		else
			fail "real receiver: not seen through Bonjour as it should be"
		fi ;;
		esac
	fi
	# (Bonjour's own answer, read by the receiver: macOS confirmed both names)
	if grep -q "Bonjour: announced as" "$log"; then
		ok "real receiver: $(grep -o 'Bonjour: announced as.*' "$log" | head -1)"
	elif [ -n "$localnet_asked" ]; then
		warn "real receiver: macOS asks someone to allow local network access, and no one does on this computer:" \
			"the announcement waits (the program said so in its window); the same code outside an app is checked"
	else
		fail "real receiver: Bonjour did not confirm the announcement"
	fi
	if ! grep -q "Bonjour: announced as" "$log"; then
		echo "     what macOS logged about it (nehelper, mDNSResponder):"
		log show --last 3m --style compact --predicate 'process == "nehelper" OR (process == "mDNSResponder" AND (eventMessage CONTAINS[c] "relios" OR eventMessage CONTAINS[c] "policy" OR eventMessage CONTAINS[c] "trust"))' 2>&1 |
			tail -40 | sed 's/^/       /'
	fi
fi
[ "$code" = 0 ] && ok "real receiver: the program ended well (exit 0)" || fail "real receiver: exit code $code"
grep -q "receiver listening" "$log" && ok "real receiver: $(grep -o 'receiver listening.*' "$log" | head -1)" ||
	fail "real receiver: it did not listen"
grep -q "receiver key made (ok)" "$log" && ok "real receiver: its key was made" || fail "real receiver: no key"
if grep -qE "ERROR: AddressSanitizer|runtime error:|SUMMARY: (Address|Undefined)" "$dir/output.txt"; then
	fail "real receiver: a sanitizer report:"
	grep -E -A30 "ERROR: AddressSanitizer|runtime error:" "$dir/output.txt" | head -60
fi
bad=$(grep -iE "$LOG_ERRORS" "$log" | grep -vE "test: |strict protection" || true)
if [ -n "$bad" ]; then
	fail "real receiver: error lines in the log:"
	echo "$bad" | head -20
else
	ok "real receiver: no error lines in the log"
fi
grep -q "receiver stopped" "$log" && ok "real receiver: it was stopped with the program" || fail "real receiver: not stopped"
sleep 1
if pgrep -f "$RECV --serve" >/dev/null 2>&1; then
	fail "real receiver: still running after the program ended"
	pkill -f "$RECV --serve" || true
else
	ok "real receiver: no receiver left running"
fi

echo
echo "app checks: $failures failure(s), $warnings warning(s)"
[ "$failures" = 0 ]
