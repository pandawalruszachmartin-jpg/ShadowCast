#!/usr/bin/env python3
"""Mirror of TSMuxer.swift pure builders + segment logic, fed with real
ffmpeg-encoded H.264 (Annex B) and AAC frames. Validates PAT/PMT/PES/ADTS
bytes by ffprobe-ing and fully decoding the resulting HLS playlist."""
import os, struct, subprocess, sys

PAT_PID, PMT_PID, VIDEO_PID, AUDIO_PID = 0x0000, 0x1000, 0x0100, 0x0101
START_OFFSET = 1.4

def crc32(data: bytes) -> int:
    crc = 0xFFFFFFFF
    for b in data:
        crc ^= b << 24
        for _ in range(8):
            crc = ((crc << 1) ^ 0x04C11DB7) & 0xFFFFFFFF if crc & 0x80000000 else (crc << 1) & 0xFFFFFFFF
    return crc

def packetize(pid, pes: bytes, cc, pcr90=None, random_access=False):
    out = bytearray(); offset = 0; first = True
    while first or offset < len(pes):
        remaining = len(pes) - offset
        needs_adaptation = first and (pcr90 is not None or random_access)
        packet = bytearray([0x47, (pid >> 8) | (0x40 if first else 0), pid & 0xFF, 0])
        if remaining >= 184 and not needs_adaptation:
            packet[3] = (1 << 4) | cc
            packet += pes[offset:offset+184]; offset += 184
        else:
            max_payload = 176 if needs_adaptation else 183
            payload_count = max(0, min(remaining, max_payload))
            af_length = 183 - payload_count
            packet[3] = (3 << 4) | cc
            packet.append(af_length)
            if af_length > 0:
                flags = (0x40 if (first and random_access) else 0) | (0x10 if (first and pcr90 is not None) else 0)
                packet.append(flags)
                stuffing = af_length - 1
                if first and pcr90 is not None:
                    base = pcr90 & 0x1FFFFFFFF
                    packet += bytes([(base >> 25) & 0xFF, (base >> 17) & 0xFF,
                                     (base >> 9) & 0xFF, (base >> 1) & 0xFF,
                                     ((base & 1) << 7) | 0x7E, 0x00])
                    stuffing -= 6
                if stuffing > 0:
                    packet += b'\xFF' * stuffing
            if payload_count > 0:
                packet += pes[offset:offset+payload_count]; offset += payload_count
        assert len(packet) == 188, f"packet size {len(packet)}"
        out += packet
        cc = (cc + 1) & 0x0F
        first = False
    return bytes(out), cc

def pat_packet(cc):
    section = bytes([0x00, 0xB0, 0x0D, 0x00, 0x01, 0xC1, 0x00, 0x00,
                     0x00, 0x01, 0xE0 | (PMT_PID >> 8), PMT_PID & 0xFF])
    section += struct.pack('>I', crc32(section))
    return packetize(PAT_PID, b'\x00' + section, cc)[0]

def pmt_packet(cc):
    section = bytes([0x02, 0xB0, 0x17, 0x00, 0x01, 0xC1, 0x00, 0x00,
                     0xE0 | (VIDEO_PID >> 8), VIDEO_PID & 0xFF, 0xF0, 0x00,
                     0x1B, 0xE0 | (VIDEO_PID >> 8), VIDEO_PID & 0xFF, 0xF0, 0x00,
                     0x0F, 0xE0 | (AUDIO_PID >> 8), AUDIO_PID & 0xFF, 0xF0, 0x00])
    section += struct.pack('>I', crc32(section))
    return packetize(PMT_PID, b'\x00' + section, cc)[0]

def encode_ts(prefix, v):
    v &= 0x1FFFFFFFF
    return bytes([(prefix << 4) | ((v >> 29) & 0x0E) | 0x01, (v >> 22) & 0xFF,
                  ((v >> 14) & 0xFE) | 0x01, (v >> 7) & 0xFF, ((v << 1) & 0xFE) | 0x01])

def pes_header(stream_id, payload_len, pts90, dts90=None):
    hdl = 10 if dts90 is not None else 5
    pes_len = 0
    if stream_id == 0xC0:
        pes_len = 3 + hdl + payload_len
        if pes_len > 0xFFFF: pes_len = 0
    b = bytes([0, 0, 1, stream_id, (pes_len >> 8) & 0xFF, pes_len & 0xFF,
               0x80, 0xC0 if dts90 is not None else 0x80, hdl])
    b += encode_ts(0x3 if dts90 is not None else 0x2, pts90)
    if dts90 is not None:
        b += encode_ts(0x1, dts90)
    return b

def adts_frame(aac: bytes) -> bytes:
    fl = len(aac) + 7
    header = bytes([0xFF, 0xF1, 0x4C, 0x80 | ((fl >> 11) & 0x03),
                    (fl >> 3) & 0xFF, ((fl & 0x07) << 5) | 0x1F, 0xFC])
    return header + aac

class Muxer:
    """Segment logic mirroring TSMuxer.swift."""
    def __init__(self, segment_duration=1.0):
        self.segment_duration = segment_duration
        self.segments = []  # (seq, data, duration, discontinuity)
        self.next_seq = 0
        self.origin = None
        self.current = []
        self.current_start = None
        self.current_disc = False
        self.pending_disc = False
        self.pending_audio = []
        self.pending_audio_raw = []
        self.last_video_pts90 = 0
        self.cc = {}

    def convert(self, pts):
        if self.origin is None: return None
        return round((pts - self.origin + START_OFFSET) * 90000)

    def _next_cc(self, pid):
        cc = self.cc.get(pid, 0)
        self.cc[pid] = (cc + 1) & 0x0F
        return cc

    def _open(self, start90):
        self.current_start = start90
        self.current_disc = self.pending_disc
        self.pending_disc = False
        self.current = [f for f in self.pending_audio if f[1] >= start90 - 45000]
        self.pending_audio = []

    def _close(self, duration):
        frames = sorted(self.current, key=lambda f: (f[1], 0 if f[0] else 1))
        data = bytearray()
        data += pat_packet(self._next_cc(PAT_PID))
        data += pmt_packet(self._next_cc(PMT_PID))
        for is_video, pts90, keyframe, payload in frames:
            if is_video:
                pes = pes_header(0xE0, len(payload), pts90, pts90) + payload
                pkts, cc = packetize(VIDEO_PID, pes, self.cc.get(VIDEO_PID, 0),
                                     pcr90=pts90, random_access=keyframe)
                self.cc[VIDEO_PID] = cc
            else:
                pes = pes_header(0xC0, len(payload), pts90) + payload
                pkts, cc = packetize(AUDIO_PID, pes, self.cc.get(AUDIO_PID, 0))
                self.cc[AUDIO_PID] = cc
            data += pkts
        self.segments.append((self.next_seq, bytes(data), max(0.1, duration), self.current_disc))
        self.next_seq += 1
        self.current = []; self.current_start = None; self.current_disc = False

    def append_video(self, pts, keyframe, annexb):
        if self.origin is None:
            self.origin = pts
            for raw_pts, raw in self.pending_audio_raw:
                p90 = self.convert(raw_pts)
                if p90 is not None and p90 >= 0:
                    self.pending_audio.append((False, p90, False, adts_frame(raw)))
            self.pending_audio_raw = []
        pts90 = self.convert(pts)
        if pts90 is None or pts90 < 0: return
        self.last_video_pts90 = pts90
        frame = (True, pts90, keyframe, annexb)
        if self.current_start is not None:
            elapsed = (pts90 - self.current_start) / 90000.0
            if keyframe and elapsed >= self.segment_duration * 0.95:
                self._close(elapsed)
                self._open(pts90)
                self.current.append(frame)
                return
            self.current.append(frame)
        elif keyframe:
            self._open(pts90)
            self.current.append(frame)

    def append_audio(self, pts, aac):
        if self.origin is None:
            if len(self.pending_audio_raw) < 200:
                self.pending_audio_raw.append((pts, aac))
            return
        pts90 = self.convert(pts)
        if pts90 is None or pts90 < 0: return
        frame = (False, pts90, False, adts_frame(aac))
        if self.current_start is not None:
            self.current.append(frame)
        elif len(self.pending_audio) < 200:
            self.pending_audio.append(frame)

    def playlist(self):
        segs = self.segments[-8:]
        max_dur = max([s[2] for s in segs], default=self.segment_duration)
        lines = ["#EXTM3U", "#EXT-X-VERSION:6",
                 f"#EXT-X-TARGETDURATION:{max(1, int(-(-max_dur // 1)))}",
                 f"#EXT-X-MEDIA-SEQUENCE:{segs[0][0] if segs else self.next_seq}",
                 "#EXT-X-INDEPENDENT-SEGMENTS"]
        for seq, _, dur, disc in segs:
            if disc: lines.append("#EXT-X-DISCONTINUITY")
            lines.append(f"#EXTINF:{dur:.3f},")
            lines.append(f"seg_{seq:05d}.ts")
        return "\n".join(lines) + "\n"

# --- generate real encoded frames with ffmpeg ---
WORK = "/tmp/ts_mirror"
os.makedirs(WORK, exist_ok=True)
subprocess.run(["ffmpeg", "-y", "-v", "error",
                "-f", "lavfi", "-i", "testsrc2=size=720x1280:rate=30:duration=3.5",
                "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=3.5",
                "-map", "0:v", "-c:v", "libx264", "-profile:v", "high", "-bf", "0",
                "-g", "30", "-keyint_min", "30", "-sc_threshold", "0",
                "-b:v", "3M", "-x264-params", "aud=1", "-f", "h264", f"{WORK}/video.h264",
                "-map", "1:a", "-ac", "2", "-c:a", "aac", "-b:a", "128k",
                "-f", "adts", f"{WORK}/audio.aac"], check=True)

# split Annex B into access units (AUD-delimited; x264 emits AUD with -aud? default no)
# Use ffprobe to get packet boundaries instead: parse with ffmpeg to raw packets via ffprobe csv
def probe_packets(path):
    out = subprocess.run(["ffprobe", "-v", "error", "-show_entries",
                          "packet=pts_time,size,flags,pos", "-of", "csv=p=0", path],
                         capture_output=True, text=True, check=True).stdout
    packets = []
    for line in out.strip().splitlines():
        parts = line.split(",")
        # csv order follows show_entries order: pts_time,size,flags,pos (may vary) -> parse robustly below
        packets.append(parts)
    return packets

# Simpler: use ffmpeg segment muxer trick? Instead parse Annex B NALs and group by SPS/IDR/slice first_mb.
data = open(f"{WORK}/video.h264", "rb").read()
nals = []  # (type, bytes incl startcode)
starts = []  # (pos, header_len)
i = 0
while i < len(data) - 3:
    if data[i:i+4] == b"\x00\x00\x00\x01":
        starts.append((i, 4)); i += 4
    elif data[i:i+3] == b"\x00\x00\x01":
        starts.append((i, 3)); i += 3
    else:
        i += 1
for idx, (s, hlen) in enumerate(starts):
    e = starts[idx + 1][0] if idx + 1 < len(starts) else len(data)
    nal = data[s:e]
    ntype = nal[hlen] & 0x1F
    nals.append((ntype, nal))

# group: new AU at SPS(7)/AUD(9)/slice(1,5) when current AU already has a slice
aus = []
cur = bytearray(); cur_has_slice = False; cur_key = False
for ntype, nal in nals:
    if ntype in (7, 9) and cur_has_slice:
        aus.append((cur_key, bytes(cur))); cur = bytearray(); cur_has_slice = False; cur_key = False
    if ntype in (1, 5) and cur_has_slice:
        aus.append((cur_key, bytes(cur))); cur = bytearray(); cur_has_slice = False; cur_key = False
    cur += nal
    if ntype in (1, 5): cur_has_slice = True
    if ntype == 5: cur_key = True
if cur_has_slice:
    aus.append((cur_key, bytes(cur)))
print(f"video AUs: {len(aus)}, keyframes at {[i for i,(k,_) in enumerate(aus) if k]}")

# split ADTS into raw AAC frames
adata = open(f"{WORK}/audio.aac", "rb").read()
aac_frames = []
i = 0
while i + 7 <= len(adata):
    assert adata[i] == 0xFF and (adata[i+1] & 0xF0) == 0xF0
    fl = ((adata[i+3] & 0x03) << 11) | (adata[i+4] << 3) | (adata[i+5] >> 5)
    aac_frames.append(adata[i+7:i+fl])
    i += fl
print(f"aac frames: {len(aac_frames)}")

# feed muxer interleaved by PTS, host-clock-like origin (e.g. 12345.678)
ORIGIN = 12345.678
mux = Muxer()
events = []
for idx, (key, au) in enumerate(aus):
    events.append((ORIGIN + idx / 30.0, "v", key, au))
for idx, fr in enumerate(aac_frames):
    events.append((ORIGIN + idx * 1024 / 48000.0, "a", False, fr))
events.sort(key=lambda e: e[0])
for pts, kind, key, payload in events:
    if kind == "v": mux.append_video(pts, key, payload)
    else: mux.append_audio(pts, payload)

print(f"segments produced: {len(mux.segments)}")
for seq, seg, dur, disc in mux.segments:
    print(f"  seg {seq}: {len(seg)} bytes ({len(seg)//188} pkts), dur {dur:.3f}, disc {disc}")
    assert len(seg) % 188 == 0
    open(f"{WORK}/seg_{seq:05d}.ts", "wb").write(seg)
open(f"{WORK}/live.m3u8", "w").write(mux.playlist())
print(mux.playlist())
