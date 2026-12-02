#!/usr/bin/env python3
"""A stand-in for relios-airplay-receiver in the program's test run (ReliosMirror --test <folder> <this file>): it
speaks the receiver's side of receiver/protocol.h as if an iPad mirrored, with a known picture and sound. The
program is the real one; only the network part (pairing, decryption: tested in receiver_*_test.py) is left out.

    --make-key <file>   writes a stand-in key (the program asks for one at its start)
    --serve             reads the settings from standard input until "start", then streams:
                        status "listening", "client", "trusted", "mirroring on", the video format, then the pictures
                        and the sound at their rate, looped, until "quit" or until standard input closes.

What it streams (environment):
    FAKE_VIDEO   Annex B H.264 or H.265 with access unit delimiters (one message per access unit)
    FAKE_CODEC   h264 | h265
    FAKE_SIZE    WxH of the pictures
    FAKE_FPS     pictures per second
    FAKE_AUDIO   ADTS AAC-LC, 44.1 kHz stereo (optional): one message per frame, compression type 4
    FAKE_LOG     a file for what it did (optional)
    FAKE_AUDIO_HOLD  <from>:<seconds>: the sound is held back that long, then sent all at once (as when the
                   program was busy and read it late): it follows on (its RTP times are the next ones)
    FAKE_AUDIO_GAP   <from>:<seconds>: no sound is sent that long (a pause at the sender: its RTP times jump)
    FAKE_LOCALNET  1: says first what the macOS receiver says while its local network permission is not given
                   ("localnet waiting": the alert is up, "localnet denied"), then "localnet allowed"
"""
import os
import struct
import sys
import threading
import time

LOG = os.environ.get('FAKE_LOG')


def log(text):
    if LOG:
        with open(LOG, 'a', encoding='utf-8') as f:
            f.write(f'{time.strftime("%H:%M:%S")} {text}\n')


def message(kind, payload):
    sys.stdout.buffer.write(b'RA' + bytes([kind, 0]) + struct.pack('<I', len(payload)) + payload)


def status(text):
    message(1, text.encode())
    sys.stdout.buffer.flush()


def access_units(data, h265):
    """Annex B split at the access unit delimiters (H.264 NAL type 9, H.265 type 35)"""
    starts = []
    i = 0
    n = len(data)
    while True:
        i = data.find(b'\x00\x00\x01', i)
        if i < 0 or i + 3 >= n:
            break
        header = data[i + 3]
        kind = (header >> 1) & 0x3F if h265 else header & 0x1F
        if kind == (35 if h265 else 9):
            start = i - 1 if i > 0 and data[i - 1] == 0 else i
            starts.append(start)
        i += 3
    units = []
    for k, s in enumerate(starts):
        e = starts[k + 1] if k + 1 < len(starts) else n
        units.append(data[s:e])
    return units


def adts_frames(data):
    frames = []
    i = 0
    while i + 7 <= len(data):
        if data[i] != 0xFF or (data[i + 1] & 0xF6) != 0xF0:
            i += 1
            continue
        protection_absent = data[i + 1] & 1
        length = ((data[i + 3] & 3) << 11) | (data[i + 4] << 3) | (data[i + 5] >> 5)
        header = 7 if protection_absent else 9
        if length < header or i + length > len(data):
            break
        frames.append(data[i + header:i + length])
        i += length
    return frames


def main():
    if len(sys.argv) == 3 and sys.argv[1] == '--make-key':
        with open(sys.argv[2], 'w') as f:
            f.write('-----BEGIN PRIVATE KEY-----\n(test stand-in)\n-----END PRIVATE KEY-----\n')
        return 0
    if len(sys.argv) != 2 or sys.argv[1] != '--serve':
        return 2

    config = []
    for line in sys.stdin:
        line = line.strip()
        if line == 'start':
            break
        config.append(line)
    log('settings: ' + ' | '.join(config))

    stop = threading.Event()

    def read_commands():
        for line in sys.stdin:
            log('command: ' + line.strip())
            if line.strip() == 'quit':
                break
        stop.set()

    threading.Thread(target=read_commands, daemon=True).start()

    h265 = os.environ.get('FAKE_CODEC', 'h264') == 'h265'
    width, height = (int(v) for v in os.environ.get('FAKE_SIZE', '1920x1080').split('x'))
    fps = float(os.environ.get('FAKE_FPS', '30'))
    with open(os.environ['FAKE_VIDEO'], 'rb') as f:
        units = access_units(f.read(), h265)
    frames = []
    if os.environ.get('FAKE_AUDIO'):
        with open(os.environ['FAKE_AUDIO'], 'rb') as f:
            frames = adts_frames(f.read())
    log(f'{len(units)} pictures ({"H.265" if h265 else "H.264"} {width}x{height} @ {fps}), {len(frames)} sound frames')
    if not units:
        status('error text=the test video has no pictures')
        return 1

    status('integrity level=test')
    status('listening port=47000')
    if os.environ.get('FAKE_LOCALNET') == '1':
        for state in ('waiting', 'denied', 'allowed'):
            status('localnet ' + state)
            time.sleep(0.3)
    time.sleep(0.5)
    status('client name=Test iPad model=iPad16,6')
    status('trusted new=0')
    status('mirroring on')
    message(4, struct.pack('<B3xHHHHHH', 2 if h265 else 1, width, height, 0, 0, width, height))
    sys.stdout.buffer.flush()

    def span(name):
        value = os.environ.get(name)
        if not value:
            return None
        start, length = (float(v) for v in value.split(':'))
        return start, start + length
    hold = span('FAKE_AUDIO_HOLD')
    gap = span('FAKE_AUDIO_GAP')

    start = time.monotonic()
    sent_v = sent_a = 0
    audio_rate = 44100.0 / 1024.0
    seq = 0
    while not stop.is_set():
        now = time.monotonic() - start
        wrote = False
        while sent_v <= now * fps:
            unit = units[sent_v % len(units)]
            wall = time.time_ns()  # (each message's own: as the receiver stamps them when it passes them on)
            header = struct.pack('<QQQB3xi', int(now * 1e9), wall, wall, 1 if h265 else 0, unit.count(b'\x00\x00\x01'))
            message(5, header + unit)
            sent_v += 1
            wrote = True
        while frames and sent_a <= now * audio_rate:
            if hold and hold[0] <= now < hold[1]:
                break  # (held back: sent late, all at once)
            if gap and gap[0] <= sent_a / audio_rate < gap[1]:
                sent_a += 1  # (left out by the sender)
                continue
            frame = frames[sent_a % len(frames)]
            wall = time.time_ns()
            header = struct.pack('<QQQIHBB', int(now * 1e9), wall, wall, (sent_a * 1024) & 0xFFFFFFFF, seq & 0xFFFF, 4, 0)
            message(6, header + frame)
            sent_a += 1
            seq += 1
            wrote = True
        if wrote:
            try:
                sys.stdout.buffer.flush()
            except BrokenPipeError:
                break
        time.sleep(0.002)
    log(f'ended: {sent_v} pictures, {sent_a} sound frames sent')
    try:
        status('mirroring off')
        status('ended')
    except BrokenPipeError:
        pass
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except BrokenPipeError:
        sys.exit(0)
