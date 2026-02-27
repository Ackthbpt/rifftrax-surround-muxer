#!/usr/bin/env bash
#
# rifftrax_mux.sh — Automated RiffTrax Surround Sound Muxer
#
# Muxes a RiffTrax MP3 commentary track into a surround sound movie file,
# using intelligent per-channel sidechain ducking to preserve the surround mix.
# Optionally auto-silences Disembaudio and auto-detects sync offset from the
# RiffTrax sync text file.
#
# Usage:
#   ./rifftrax_mux.sh [OPTIONS] <movie_file> <rifftrax_mp3>
#
# Examples:
#   # Full auto — provide the RiffTrax sync txt file
#   ./rifftrax_mux.sh -d sync.txt movie.mkv rifftrax.mp3
#
#   # Manual sync offset, no Disembaudio removal
#   ./rifftrax_mux.sh -s 32.5 movie.mkv rifftrax.mp3
#
#   # Loud action movie preset with sync file
#   ./rifftrax_mux.sh -d sync.txt --duck-target -24 --hold 750 \
#       --rifftrax-weight 0.9 movie.mkv rifftrax.mp3
#
#   # Dry run to preview what would happen
#   ./rifftrax_mux.sh --dry-run -d sync.txt movie.mkv rifftrax.mp3
#
# Dependencies: ffmpeg, ffprobe, mkvtoolnix (mkvmerge, mkvextract), python3
#
# The script will:
#   1. Parse the sync txt file for Disembaudio timestamps and sync offset
#   2. Probe the movie file for audio track info (codec, channels, layout)
#   3. Extract the audio track from the MKV
#   4. Auto-silence Disembaudio lines using energy detection at known timestamps
#   5. Prepend silence to the RiffTrax MP3 for sync alignment
#   6. Normalize and compress the RiffTrax track for consistent levels
#   7. Apply per-channel sidechain ducking:
#      - Center channel:  aggressive (configurable, default 3:1)
#      - Front L/R:       moderate  (configurable, default 1.5:1)
#      - Surrounds:       gentle    (configurable, default 1.2:1)
#      - LFE:             untouched
#   8. Mix the RiffTrax commentary into the center channel
#   9. Reassemble into a surround stream and mux back into the MKV
#
# Author: Claude (Anthropic) + Paul
# License: MIT (do whatever you want with it).

set -euo pipefail

# =============================================================================
# DEFAULTS
# =============================================================================
SYNC_OFFSET=""
DISEMBAUDIO_FILE=""
RIFFTRAX_WEIGHT=0.8  # How loud RiffTrax sits in center channel (0.0-1.0)
OUTPUT_FILE=""
AUDIO_TRACK=""        # Auto-detect by default
DRY_RUN=false
KEEP_TEMP=false
NORMALIZE_RIFFTRAX=true
COMPRESS_RIFFTRAX=true
COMPRESS_RATIO=3
COMPRESS_THRESHOLD=-20  # dB
WORK_DIR=""
VERBOSE=false
DISEMBAUDIO_SEARCH_WINDOW=5.0  # seconds to search around each timestamp
DISEMBAUDIO_SILENCE_PAD=0.3    # seconds of padding around detected audio
RT_START=""                    # where in the MP3 to start (trim everything before)
MOVIE_START=""                 # where in the movie the commentary should begin
DUCK_TARGET_DB=-18             # target level for movie during commentary (dB)
HOLD_MS=500                    # how long duck stays engaged after speech stops (ms)
OUTPUT_CODEC=""                # override output audio codec (default: match original)
PREVIEW_START=""               # preview mode: start time in seconds
PREVIEW_DURATION=""            # preview mode: duration in seconds (default: 300 = 5min)
PREVIEW_START_RAW=""
PREVIEW_DUR_RAW=""

# =============================================================================
# COLORS / OUTPUT
# =============================================================================
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

info()    { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
step()    { echo -e "\n${CYAN}[STEP]${NC} ${BOLD}$*${NC}"; }
detail()  { $VERBOSE && echo -e "       $*" || true; }

# =============================================================================
# USAGE
# =============================================================================
usage() {
    cat <<'EOF'
Usage: rifftrax_mux.sh [OPTIONS] <movie_file> <rifftrax_mp3>

Required:
  <movie_file>          MKV file containing the movie with surround audio
  <rifftrax_mp3>        RiffTrax MP3 commentary file

Disembaudio / Sync:
  -d, --disembaudio FILE  RiffTrax sync text file (full txt or just timestamps)
                          Auto-silences Disembaudio lines.
                          Accepts the full RiffTrax txt file or a simple file
                          with one sync line per row:
                            DVD_TIME<tab>LINE_TEXT<tab>RIFFTRAX_TIME
                          or just:
                            RIFFTRAX_TIME
                          Times can be M:SS, MM:SS, H:MM:SS, or seconds.
  --rt-start SECONDS      Where in the RiffTrax MP3 the actual commentary begins
                          (the "pause" point). Everything before this is trimmed.
                          Accepts M:SS, H:MM:SS, or raw seconds.
                          Example: --rt-start 2:38
  --movie-start SECONDS   Where in the movie to begin commentary (e.g., when the
                          studio logo fades). Silence is prepended to align.
                          Accepts M:SS, H:MM:SS, or raw seconds.
                          Example: --movie-start 0:05
  -s, --sync SECONDS      Manual sync override: raw seconds of silence to prepend
                          AFTER trimming. Overrides --movie-start if both given.
  --skip-disembaudio      Parse -d file but don't silence Disembaudio lines
  --de-search N           Search window around timestamps (default: 3.0s)
  --de-pad N              Silence padding around detected audio (default: 0.15s)

Ducking:
  --duck-target N      Target dB for movie during commentary (default: -18)
                         Lower = quieter movie. Try -12 for gentle, -24 for heavy.
  --hold MS            How long duck stays engaged after speech stops (default: 500)
                         Increase for rapid-fire jokes. Try 750 or 1000.
  --rifftrax-weight N  Commentary volume 0.0-1.0  (default: 0.8)

RiffTrax Processing:
  --no-normalize        Skip RiffTrax loudness normalization
  --no-compress         Skip RiffTrax dynamic compression
  --compress-ratio N    RiffTrax compression ratio (default: 3)
  --compress-thresh N   RiffTrax compress threshold dB (default: -20)

Output:
  -o, --output FILE     Output filename (default: <input>_riffed.mkv)
  -t, --track N         Audio track index to use (default: auto-detect)
  --audio-codec CODEC   Output audio codec: opus, aac, ac3, eac3, flac, vorbis
                          (default: match original, DTS/TrueHD fall back to opus)

Misc:
  --preview START[,DUR]  Process only a segment for quick testing.
                          START = where to begin (e.g., 30:00)
                          DUR = duration (default: 5:00). E.g., --preview 30:00,10:00
  --dry-run             Show what would be done without doing it
  --keep-temp           Don't delete temporary working files
  --work-dir DIR        Custom temp directory (default: auto-created)
  -v, --verbose         Verbose output
  -h, --help            Show this help
EOF
    exit "${1:-0}"
}

# =============================================================================
# ARGUMENT PARSING
# =============================================================================
POSITIONAL=()
SKIP_DISEMBAUDIO=false

while [[ $# -gt 0 ]]; do
    case $1 in
        -s|--sync)            SYNC_OFFSET="$2"; shift 2 ;;
        -d|--disembaudio)     DISEMBAUDIO_FILE="$2"; shift 2 ;;
        --rt-start)           RT_START="$2"; shift 2 ;;
        --movie-start)        MOVIE_START="$2"; shift 2 ;;
        --skip-disembaudio)   SKIP_DISEMBAUDIO=true; shift ;;
        --de-search)          DISEMBAUDIO_SEARCH_WINDOW="$2"; shift 2 ;;
        --de-pad)             DISEMBAUDIO_SILENCE_PAD="$2"; shift 2 ;;
        --duck-target)        DUCK_TARGET_DB="$2"; shift 2 ;;
        --audio-codec)        OUTPUT_CODEC="$2"; shift 2 ;;
        --preview)
            # --preview 30:00 or --preview 30:00,5:00
            IFS=',' read -r PREVIEW_START_RAW PREVIEW_DUR_RAW <<< "$2"
            shift 2 ;;
        --rifftrax-weight)    RIFFTRAX_WEIGHT="$2"; shift 2 ;;
        --hold)               HOLD_MS="$2"; shift 2 ;;
        --no-normalize)       NORMALIZE_RIFFTRAX=false; shift ;;
        --no-compress)        COMPRESS_RIFFTRAX=false; shift ;;
        --compress-ratio)     COMPRESS_RATIO="$2"; shift 2 ;;
        --compress-thresh)    COMPRESS_THRESHOLD="$2"; shift 2 ;;
        -o|--output)          OUTPUT_FILE="$2"; shift 2 ;;
        -t|--track)           AUDIO_TRACK="$2"; shift 2 ;;
        --dry-run)            DRY_RUN=true; shift ;;
        --keep-temp)          KEEP_TEMP=true; shift ;;
        --work-dir)           WORK_DIR="$2"; shift 2 ;;
        -v|--verbose)         VERBOSE=true; shift ;;
        -h|--help)            usage 0 ;;
        -*)                   error "Unknown option: $1"; usage 1 ;;
        *)                    POSITIONAL+=("$1"); shift ;;
    esac
done

if [[ ${#POSITIONAL[@]} -ne 2 ]]; then
    error "Expected 2 arguments: <movie_file> <rifftrax_mp3>"
    usage 1
fi

MOVIE_FILE="${POSITIONAL[0]}"
RIFFTRAX_FILE="${POSITIONAL[1]}"

# =============================================================================
# VALIDATION
# =============================================================================
check_deps() {
    local missing=()
    for cmd in ffmpeg ffprobe mkvmerge mkvextract python3; do
        if ! command -v "$cmd" &>/dev/null; then
            missing+=("$cmd")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        error "Missing required tools: ${missing[*]}"
        echo "  ffmpeg:      https://ffmpeg.org/download.html"
        echo "  mkvtoolnix:  https://mkvtoolnix.download/"
        echo "  python3:     https://python.org/"
        exit 1
    fi
}

validate_inputs() {
    [[ -f "$MOVIE_FILE" ]]    || { error "Movie file not found: $MOVIE_FILE"; exit 1; }
    [[ -f "$RIFFTRAX_FILE" ]] || { error "RiffTrax file not found: $RIFFTRAX_FILE"; exit 1; }
    if [[ -n "$DISEMBAUDIO_FILE" && ! -f "$DISEMBAUDIO_FILE" ]]; then
        error "Disembaudio sync file not found: $DISEMBAUDIO_FILE"
        exit 1
    fi
}

check_deps
validate_inputs

# =============================================================================
# TIME PARSING HELPER
# =============================================================================
# Converts M:SS, MM:SS, H:MM:SS, or raw seconds to seconds (float)
parse_time() {
    local t="$1"
    # Already a plain number?
    if [[ "$t" =~ ^[0-9]*\.?[0-9]+$ ]]; then
        echo "$t"
        return
    fi
    # H:MM:SS or M:SS or MM:SS
    python3 -c "
parts = '$t'.split(':')
if len(parts) == 3:
    print(int(parts[0]) * 3600 + int(parts[1]) * 60 + float(parts[2]))
elif len(parts) == 2:
    print(int(parts[0]) * 60 + float(parts[1]))
else:
    raise ValueError('Cannot parse time: $t')
"
}

# Convert flag values if provided
if [[ -n "$RT_START" ]]; then
    RT_START=$(parse_time "$RT_START")
    info "RiffTrax trim point: ${RT_START}s"
fi
if [[ -n "$MOVIE_START" ]]; then
    MOVIE_START=$(parse_time "$MOVIE_START")
    info "Movie commentary start: ${MOVIE_START}s"
fi

# Parse preview mode
if [[ -n "${PREVIEW_START_RAW:-}" ]]; then
    PREVIEW_START=$(parse_time "$PREVIEW_START_RAW")
    if [[ -n "${PREVIEW_DUR_RAW:-}" ]]; then
        PREVIEW_DURATION=$(parse_time "$PREVIEW_DUR_RAW")
    else
        PREVIEW_DURATION=300
    fi
    info "Preview mode: ${PREVIEW_DURATION}s starting at ${PREVIEW_START}s"
fi

# =============================================================================
# INTERACTIVE PROMPTS FOR MISSING VALUES
# =============================================================================

# Prompt for rt-start if not provided
if [[ -z "$RT_START" ]]; then
    echo ""
    echo -e "${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "${BOLD}Where in the RiffTrax MP3 does the actual commentary begin?${NC}"
    echo ""
    echo "  Listen to the MP3 and find where they say to pause/start the movie."
    echo "  Everything before this point (the jingle, intros) will be trimmed."
    echo ""
    echo "  Accepts: seconds (158), M:SS (2:38), or H:MM:SS (0:02:38)"
    echo "  Enter 0 to skip trimming (use the entire MP3 as-is)."
    echo ""
    read -rp "  RiffTrax trim point: " RT_START_INPUT
    echo -e "${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    RT_START=$(parse_time "$RT_START_INPUT")
    if (( $(echo "$RT_START == 0" | bc -l) )); then
        RT_START=""
        info "No trimming — using entire RiffTrax MP3"
    else
        info "RiffTrax trim point: ${RT_START}s"
    fi
fi

# Prompt for movie-start if neither --movie-start nor -s were provided
if [[ -z "$MOVIE_START" && -z "$SYNC_OFFSET" ]]; then
    echo ""
    echo -e "${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "${BOLD}Where in the movie should the commentary start?${NC}"
    echo ""
    echo "  This is the point in the movie where the RiffTrax instructions say"
    echo "  to unpause/hit play (e.g., when the studio logo fades, when a"
    echo "  specific title card appears, etc.)."
    echo ""
    echo "  Watch the first minute of the movie and note the timestamp, or"
    echo "  check the RiffTrax instructions."
    echo ""
    echo "  Accepts: seconds (5), M:SS (0:05), or H:MM:SS (0:00:05)"
    echo "  Enter 0 if commentary should start at the very beginning."
    echo ""
    read -rp "  Movie start point: " MOVIE_START_INPUT
    echo -e "${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    MOVIE_START=$(parse_time "$MOVIE_START_INPUT")
    info "Movie start point: ${MOVIE_START}s"
fi

# =============================================================================
# RESOLVE SYNC OFFSET
# =============================================================================
# Priority:
#   1. -s / --sync   → use directly as seconds of silence to prepend
#   2. --movie-start → use as seconds of silence to prepend (after trim)
#
# --rt-start controls WHERE to cut the RiffTrax MP3 (independent of sync).

if [[ -n "$SYNC_OFFSET" ]]; then
    if ! [[ "$SYNC_OFFSET" =~ ^[0-9]*\.?[0-9]+$ ]]; then
        SYNC_OFFSET=$(parse_time "$SYNC_OFFSET")
    fi
    info "Sync offset (from -s flag): ${SYNC_OFFSET}s"
elif [[ -n "$MOVIE_START" ]]; then
    SYNC_OFFSET="$MOVIE_START"
    info "Sync offset (from --movie-start): ${SYNC_OFFSET}s"
else
    SYNC_OFFSET="0"
fi

# =============================================================================
# SETUP
# =============================================================================
MOVIE_BASENAME="$(basename "${MOVIE_FILE%.*}")"
if [[ -z "$OUTPUT_FILE" ]]; then
    if [[ -n "$PREVIEW_START" ]]; then
        OUTPUT_FILE="$(dirname "$MOVIE_FILE")/${MOVIE_BASENAME}_riffed_preview.mkv"
    else
        OUTPUT_FILE="$(dirname "$MOVIE_FILE")/${MOVIE_BASENAME}_riffed.mkv"
    fi
fi

if [[ -z "$WORK_DIR" ]]; then
    WORK_DIR="$(mktemp -d -t rifftrax_mux.XXXXXX)"
fi
mkdir -p "$WORK_DIR"

cleanup() {
    if ! $KEEP_TEMP && [[ -d "$WORK_DIR" ]]; then
        info "Cleaning up temp files in $WORK_DIR"
        rm -rf "$WORK_DIR"
    elif $KEEP_TEMP; then
        info "Temp files preserved in: $WORK_DIR"
    fi
}
trap cleanup EXIT

info "Working directory: $WORK_DIR"

# =============================================================================
# EMBEDDED PYTHON HELPER
# =============================================================================
cat > "$WORK_DIR/rifftrax_helper.py" << 'PYTHON_HELPER'
#!/usr/bin/env python3
"""
RiffTrax Helper — Parses sync files and silences Disembaudio.

Usage:
  python3 rifftrax_helper.py parse <sync_file>
  python3 rifftrax_helper.py silence <input_wav> <output_wav> <timestamps_json> \
      [search_window] [silence_pad]
"""

import sys
import os
import re
import json
import struct
import wave
import math


def time_to_seconds(t: str) -> float:
    """Convert time string (H:MM:SS, M:SS, MM:SS, or raw seconds) to float."""
    t = t.strip()
    try:
        return float(t)
    except ValueError:
        pass

    parts = t.split(":")
    if len(parts) == 3:
        h, m, s = parts
        return int(h) * 3600 + int(m) * 60 + float(s)
    elif len(parts) == 2:
        m, s = parts
        return int(m) * 60 + float(s)
    else:
        raise ValueError(f"Cannot parse time: '{t}'")


def parse_sync_file(filepath: str) -> dict:
    """
    Parse a RiffTrax sync text file.

    Supports:
    1. Full RiffTrax txt — finds "DISEMBAUDIO SYNCH LINES" header, parses table.
       The table alternates: "DVD_TIME<ws>Line text" then "RIFFTRAX_TIME" on next line.
    2. Simple file — one entry per line:
         DVD_TIME<tab>text<tab>RIFFTRAX_TIME
       or: DVD_TIME<tab>RIFFTRAX_TIME
       or: RIFFTRAX_TIME (just timestamps)

    Returns dict with sync_offset_seconds, rifftrax_timestamps, dvd_timestamps, pairs.
    """
    with open(filepath, "r", encoding="utf-8", errors="replace") as f:
        content = f.read()

    lines = content.splitlines()

    # Look for Disembaudio section header
    header_idx = None
    for i, line in enumerate(lines):
        if re.search(r"DISEMBAUDIO\s+SYNC[H]?\s+LINES", line, re.IGNORECASE):
            header_idx = i
            break

    pairs = []

    if header_idx is not None:
        table_lines = lines[header_idx + 1:]
        data_lines = []
        for line in table_lines:
            stripped = line.strip()
            if not stripped:
                continue
            # Stop at next section
            if re.match(r"^-=\s+", stripped) and "DISEMBAUDIO" not in stripped.upper():
                break
            # Skip table header lines (e.g. "DVD | Line | RiffTrax")
            if re.match(r"^(DVD|Line|RiffTrax)", stripped, re.IGNORECASE):
                continue
            if "|" in stripped and not re.match(r"^\d", stripped):
                continue
            data_lines.append(stripped)

        # Detect alternating format (DVD line, then RT timestamp on next line)
        time_pattern = re.compile(r"^\d{1,2}:\d{2}(?::\d{2})?$")

        alternating = True
        for i, dl in enumerate(data_lines):
            if i % 2 == 1:
                if not time_pattern.match(dl):
                    alternating = False
                    break
            else:
                if not re.match(r"^\d{1,2}:\d{2}", dl):
                    alternating = False
                    break

        if alternating and len(data_lines) >= 2:
            for i in range(0, len(data_lines) - 1, 2):
                dvd_line = data_lines[i]
                rt_line = data_lines[i + 1]
                parts = re.split(r"\t+|\s{2,}", dvd_line, maxsplit=1)
                dvd_time_str = parts[0].strip()
                line_text = parts[1].strip() if len(parts) > 1 else ""
                rt_time_str = rt_line.strip()
                try:
                    pairs.append({
                        "dvd_time": time_to_seconds(dvd_time_str),
                        "line_text": line_text,
                        "rifftrax_time": time_to_seconds(rt_time_str),
                    })
                except ValueError:
                    continue
        else:
            for dl in data_lines:
                parts = re.split(r"\t+", dl)
                if len(parts) >= 3:
                    try:
                        pairs.append({
                            "dvd_time": time_to_seconds(parts[0]),
                            "line_text": parts[1].strip(),
                            "rifftrax_time": time_to_seconds(parts[2]),
                        })
                    except ValueError:
                        continue
                elif len(parts) == 2:
                    try:
                        pairs.append({
                            "dvd_time": time_to_seconds(parts[0]),
                            "line_text": "",
                            "rifftrax_time": time_to_seconds(parts[1]),
                        })
                    except ValueError:
                        continue
    else:
        # Simple format
        for line in lines:
            stripped = line.strip()
            if not stripped or stripped.startswith("#"):
                continue
            parts = re.split(r"\t+", stripped)
            if len(parts) >= 3:
                try:
                    pairs.append({
                        "dvd_time": time_to_seconds(parts[0]),
                        "line_text": parts[1].strip(),
                        "rifftrax_time": time_to_seconds(parts[2]),
                    })
                except ValueError:
                    continue
            elif len(parts) == 2:
                try:
                    pairs.append({
                        "dvd_time": time_to_seconds(parts[0]),
                        "line_text": "",
                        "rifftrax_time": time_to_seconds(parts[1]),
                    })
                except ValueError:
                    continue
            elif len(parts) == 1:
                try:
                    pairs.append({
                        "dvd_time": None,
                        "line_text": "",
                        "rifftrax_time": time_to_seconds(parts[0]),
                    })
                except ValueError:
                    continue

    # Calculate sync offset from pairs with both timestamps
    offsets = []
    for p in pairs:
        if p["dvd_time"] is not None:
            offsets.append(p["rifftrax_time"] - p["dvd_time"])

    sync_offset = None
    if offsets:
        offsets.sort()
        mid = len(offsets) // 2
        sync_offset = offsets[mid] if len(offsets) % 2 else (offsets[mid - 1] + offsets[mid]) / 2

        if len(offsets) > 1:
            spread = max(offsets) - min(offsets)
            if spread > 3.0:
                print(
                    f"WARNING: Sync offset varies by {spread:.1f}s — possible drift",
                    file=sys.stderr,
                )

    return {
        "sync_offset_seconds": sync_offset,
        "rifftrax_timestamps": [p["rifftrax_time"] for p in pairs],
        "dvd_timestamps": [p["dvd_time"] for p in pairs if p["dvd_time"] is not None],
        "pairs": pairs,
        "num_lines": len(pairs),
    }


def silence_disembaudio(
    input_wav: str,
    output_wav: str,
    timestamps: list,
    search_window: float = 3.0,
    silence_pad: float = 0.15,
):
    """
    Silence Disembaudio lines in a RiffTrax WAV file using energy detection.

    For each timestamp:
    1. Look at a window of audio centered on the timestamp
    2. Compute RMS energy in small frames to find where speech starts/stops
    3. Silence that region with short fades for smooth transitions
    """
    with wave.open(input_wav, "rb") as wf:
        n_channels = wf.getnchannels()
        sampwidth = wf.getsampwidth()
        framerate = wf.getframerate()
        n_frames = wf.getnframes()
        raw_data = wf.readframes(n_frames)

    # Convert to integer samples
    if sampwidth == 2:
        fmt = f"<{n_frames * n_channels}h"
        samples = list(struct.unpack(fmt, raw_data))
    elif sampwidth == 3:
        samples = []
        for i in range(0, len(raw_data), 3):
            val = int.from_bytes(raw_data[i:i + 3], byteorder="little", signed=True)
            samples.append(val)
    elif sampwidth == 4:
        fmt = f"<{n_frames * n_channels}i"
        samples = list(struct.unpack(fmt, raw_data))
    else:
        fmt = f"<{n_frames * n_channels}h"
        samples = list(struct.unpack(fmt, raw_data))

    max_val = (2 ** (sampwidth * 8 - 1)) - 1
    total_samples = len(samples)

    frame_size = int(framerate * 0.02)  # 20ms analysis frames
    silence_count = 0

    for ts in timestamps:
        center_sample = int(ts * framerate) * n_channels
        half_window = int(search_window / 2.0 * framerate) * n_channels

        win_start = max(0, center_sample - half_window)
        win_end = min(total_samples, center_sample + half_window)
        if win_start >= win_end:
            continue

        # Compute per-frame RMS energy
        frame_samples = frame_size * n_channels
        energies = []
        frame_positions = []

        pos = win_start
        while pos + frame_samples <= win_end:
            frame = samples[pos:pos + frame_samples]
            rms = math.sqrt(sum(s * s for s in frame) / len(frame)) / max_val
            energies.append(rms)
            frame_positions.append(pos)
            pos += frame_samples

        if not energies:
            continue

        # Noise floor from quietest 20% of frames
        sorted_e = sorted(energies)
        noise_idx = max(1, len(sorted_e) // 5)
        noise_floor = sorted_e[noise_idx - 1]

        # Speech threshold: well above noise floor
        threshold = max(noise_floor * 4.0, 0.005)

        # Find ALL active frames in the window and silence the entire span
        # from first speech to last speech. This handles long lines where
        # Disembaudio pauses mid-sentence, which the old single-cluster
        # approach would miss.
        above = [e > threshold for e in energies]

        # Find first and last frame above threshold
        first_active = None
        last_active = None
        for idx_e, is_above in enumerate(above):
            if is_above:
                if first_active is None:
                    first_active = idx_e
                last_active = idx_e

        if first_active is not None:
            sil_start = frame_positions[first_active]
            sil_end = frame_positions[last_active] + frame_samples if last_active < len(frame_positions) else win_end

            # Padding
            pad = int(silence_pad * framerate) * n_channels
            sil_start = max(0, sil_start - pad)
            sil_end = min(total_samples, sil_end + pad)

            # Smooth fades (30ms)
            fade_len = int(0.03 * framerate) * n_channels

            # Fade out before silence
            fo_start = max(0, sil_start - fade_len)
            for j in range(fo_start, sil_start):
                progress = (j - fo_start) / max(1, sil_start - fo_start)
                samples[j] = int(samples[j] * (1.0 - progress))

            # Silence
            for j in range(sil_start, min(sil_end, total_samples)):
                samples[j] = 0

            # Fade in after silence
            fi_end = min(total_samples, sil_end + fade_len)
            for j in range(sil_end, fi_end):
                progress = (j - sil_end) / max(1, fi_end - sil_end)
                if j < total_samples:
                    samples[j] = int(samples[j] * progress)

            silence_count += 1
            dur_ms = (sil_end - sil_start) / n_channels / framerate * 1000
            print(f"  Silenced at {ts:.1f}s ({dur_ms:.0f}ms detected)", file=sys.stderr)

    # Write output
    if sampwidth == 2:
        out_data = struct.pack(f"<{len(samples)}h", *samples)
    elif sampwidth == 3:
        out_data = b"".join(
            s.to_bytes(3, byteorder="little", signed=True) for s in samples
        )
    elif sampwidth == 4:
        out_data = struct.pack(f"<{len(samples)}i", *samples)
    else:
        out_data = struct.pack(f"<{len(samples)}h", *samples)

    with wave.open(output_wav, "wb") as wf:
        wf.setnchannels(n_channels)
        wf.setsampwidth(sampwidth)
        wf.setframerate(framerate)
        wf.writeframes(out_data)

    print(f"  Silenced {silence_count}/{len(timestamps)} Disembaudio lines", file=sys.stderr)


def duck_and_mix(
    movie_wav: str,
    rifftrax_wav: str,
    output_wav: str,
    duck_target_db: float = -18.0,
    rt_volume: float = 0.8,
    fade_ms: float = 150.0,
    center_duck: float = 1.0,
    lr_duck: float = 0.5,
    surround_duck: float = 0.3,
    lfe_duck: float = 0.0,
    mv_channels_override: int = None,
    mv_rate_override: int = None,
    hold_ms: float = 500.0,
):
    """Level-based ducking with numpy acceleration (pure Python fallback)."""

    try:
        import numpy as np
        HAS_NUMPY = True
        print("  Using numpy acceleration", file=sys.stderr)
    except ImportError:
        HAS_NUMPY = False
        print("  numpy not found, using pure Python (slower)", file=sys.stderr)

    # Read RiffTrax (mono) — always WAV
    with wave.open(rifftrax_wav, "rb") as wf:
        rt_channels = wf.getnchannels()
        rt_sw = wf.getsampwidth()
        rt_rate = wf.getframerate()
        rt_frames = wf.getnframes()
        rt_raw = wf.readframes(rt_frames)

    # Read movie — raw PCM if overrides provided, otherwise WAV
    is_raw = mv_channels_override is not None and mv_rate_override is not None
    if is_raw:
        mv_channels = mv_channels_override
        mv_sw = 2  # always s16le
        mv_rate = mv_rate_override
        with open(movie_wav, "rb") as f:
            mv_raw = f.read()
        mv_frames = len(mv_raw) // (mv_sw * mv_channels)
    else:
        with wave.open(movie_wav, "rb") as wf:
            mv_channels = wf.getnchannels()
            mv_sw = wf.getsampwidth()
            mv_rate = wf.getframerate()
            mv_frames = wf.getnframes()
            mv_raw = wf.readframes(mv_frames)

    print(f"  Movie: {mv_channels}ch, {mv_sw*8}bit, {mv_rate}Hz, {mv_frames} frames{'  (raw PCM)' if is_raw else ''}", file=sys.stderr)
    print(f"  RiffTrax: {rt_channels}ch, {rt_sw*8}bit, {rt_rate}Hz, {rt_frames} frames", file=sys.stderr)

    # Decode samples
    if HAS_NUMPY:
        dtype_map = {2: np.int16, 4: np.int32}
        mv_dtype = dtype_map.get(mv_sw, np.int16)
        rt_dtype = dtype_map.get(rt_sw, np.int16)
        mv_samples = np.frombuffer(mv_raw, dtype=mv_dtype).copy()
        rt_samples = np.frombuffer(rt_raw, dtype=rt_dtype).copy()
        mv_max = float(np.iinfo(mv_dtype).max)
        rt_max = float(np.iinfo(rt_dtype).max)
    else:
        import array as arr
        if mv_sw == 2:
            mv_samples = arr.array('h'); mv_samples.frombytes(mv_raw); mv_max = 32767.0
        elif mv_sw == 4:
            mv_samples = arr.array('i'); mv_samples.frombytes(mv_raw); mv_max = 2147483647.0
        else:
            mv_samples = [int.from_bytes(mv_raw[i:i+mv_sw], "little", signed=True) for i in range(0, len(mv_raw), mv_sw)]
            mv_max = float((2 ** (mv_sw * 8 - 1)) - 1)
        if rt_sw == 2:
            rt_samples = arr.array('h'); rt_samples.frombytes(rt_raw); rt_max = 32767.0
        elif rt_sw == 4:
            rt_samples = arr.array('i'); rt_samples.frombytes(rt_raw); rt_max = 2147483647.0
        else:
            rt_samples = [int.from_bytes(rt_raw[i:i+rt_sw], "little", signed=True) for i in range(0, len(rt_raw), rt_sw)]
            rt_max = float((2 ** (rt_sw * 8 - 1)) - 1)

    # =========================================================================
    # SPEECH DETECTION
    # =========================================================================
    analysis_window = int(rt_rate * 0.05)
    num_windows = rt_frames // analysis_window

    if HAS_NUMPY:
        usable_rt = num_windows * analysis_window * rt_channels
        rt_float = rt_samples[:usable_rt].astype(np.float64)
        rt_reshaped = rt_float.reshape(num_windows, analysis_window * rt_channels)
        rt_energy = np.sqrt(np.mean(rt_reshaped ** 2, axis=1)) / rt_max
    else:
        rt_energy = []
        for w in range(num_windows):
            start = w * analysis_window * rt_channels
            end = start + analysis_window * rt_channels
            if end > len(rt_samples):
                break
            chunk = rt_samples[start:end]
            rms = math.sqrt(sum(float(s) ** 2 for s in chunk) / len(chunk)) / rt_max
            rt_energy.append(rms)

    if HAS_NUMPY:
        sorted_energy = np.sort(rt_energy)
    else:
        sorted_energy = sorted(rt_energy)
    noise_floor = sorted_energy[len(sorted_energy) // 5]
    median_energy = sorted_energy[len(sorted_energy) // 2]
    speech_threshold = max(float(noise_floor) * 8.0, float(median_energy) * 1.5, 0.02)
    print(f"  Speech detection: noise_floor={noise_floor:.4f}, median={median_energy:.4f}, threshold={speech_threshold:.4f}", file=sys.stderr)

    # Speech map with hold
    hold_windows = max(1, int((hold_ms / 1000.0) / 0.05))  # hold after speech ends
    if HAS_NUMPY:
        speech_map = (rt_energy > speech_threshold).astype(np.int32)
        extended_map = speech_map.copy()
        for h in range(1, hold_windows + 1):
            extended_map[h:] = np.maximum(extended_map[h:], speech_map[:-h])
    else:
        speech_map = [1 if e > speech_threshold else 0 for e in rt_energy]
        extended_map = list(speech_map)
        for i in range(len(speech_map)):
            if speech_map[i]:
                for j in range(1, hold_windows + 1):
                    if i + j < len(extended_map):
                        extended_map[i + j] = 1

    speech_regions = int(np.sum(extended_map)) if HAS_NUMPY else sum(extended_map)
    total_regions = len(extended_map)
    speech_pct = speech_regions / max(1, total_regions) * 100
    print(f"  Speech detected: {speech_pct:.1f}% of track ({speech_regions}/{total_regions} windows)", file=sys.stderr)

    # =========================================================================
    # ENVELOPE
    # =========================================================================
    duck_target_linear = 10 ** (duck_target_db / 20.0)
    fade_samples_count = int(fade_ms / 1000.0 * mv_rate)
    fade_windows = max(1, int(fade_samples_count / analysis_window))

    if HAS_NUMPY:
        envelope = np.where(extended_map > 0, duck_target_linear, 1.0)
    else:
        envelope = [duck_target_linear if extended_map[w] else 1.0 for w in range(len(extended_map))]

    # Smooth (must be sequential — can't vectorize easily)
    smoothed = list(envelope) if not HAS_NUMPY else envelope.copy()
    step = (1.0 - duck_target_linear) / fade_windows
    for i in range(1, len(smoothed)):
        if smoothed[i] < smoothed[i - 1]:
            smoothed[i] = max(duck_target_linear, smoothed[i - 1] - step)
        elif smoothed[i] > smoothed[i - 1]:
            smoothed[i] = min(1.0, smoothed[i - 1] + step)
    if HAS_NUMPY:
        smoothed = np.array(smoothed)

    # =========================================================================
    # CHANNEL LAYOUT
    # =========================================================================
    if mv_channels == 8:
        channel_duck = [lr_duck, lr_duck, center_duck, lfe_duck,
                        surround_duck, surround_duck, surround_duck, surround_duck]
        center_idx = 2; layout_name = "7.1"
    elif mv_channels == 6:
        channel_duck = [lr_duck, lr_duck, center_duck, lfe_duck,
                        surround_duck, surround_duck]
        center_idx = 2; layout_name = "5.1"
    elif mv_channels == 2:
        channel_duck = [center_duck, center_duck]
        center_idx = -1; layout_name = "stereo"
    else:
        channel_duck = [center_duck] * mv_channels
        center_idx = 0; layout_name = f"{mv_channels}ch"

    print(f"  Layout: {layout_name}, duck amounts: {channel_duck}", file=sys.stderr)
    print(f"  Duck target linear: {duck_target_linear:.6f} ({duck_target_db}dB)", file=sys.stderr)

    # =========================================================================
    # AUTO-LEVEL MATCHING
    # =========================================================================
    measure_frames = min(mv_rate * 60, mv_frames // 2)
    measure_start = mv_frames // 4
    ci = center_idx if center_idx >= 0 else 0

    if HAS_NUMPY:
        mv_2d_full = mv_samples[:mv_frames * mv_channels].reshape(mv_frames, mv_channels)
        center_slice = mv_2d_full[measure_start:measure_start + measure_frames, ci].astype(np.float64)
        mv_rms = float(np.sqrt(np.mean(center_slice ** 2))) / mv_max

        rt_ms = min(measure_start, rt_frames // 4)
        rt_slice = rt_samples[rt_ms * rt_channels:(rt_ms + measure_frames) * rt_channels].astype(np.float64)
        rt_rms = float(np.sqrt(np.mean(rt_slice ** 2))) / rt_max
    else:
        mv_rms_sum = 0.0; mv_rms_count = 0
        for f in range(measure_start, min(measure_start + measure_frames, mv_frames)):
            idx = f * mv_channels + ci
            if idx < len(mv_samples):
                mv_rms_sum += float(mv_samples[idx]) ** 2; mv_rms_count += 1
        mv_rms = math.sqrt(mv_rms_sum / max(1, mv_rms_count)) / mv_max
        rt_ms = min(measure_start, rt_frames // 4)
        rt_rms_sum = 0.0; rt_rms_count = 0
        for f in range(rt_ms, min(rt_ms + measure_frames, rt_frames)):
            idx = f * rt_channels
            if idx < len(rt_samples):
                rt_rms_sum += float(rt_samples[idx]) ** 2; rt_rms_count += 1
        rt_rms = math.sqrt(rt_rms_sum / max(1, rt_rms_count)) / rt_max

    if rt_rms > 0 and mv_rms > 0:
        level_ratio = mv_rms / rt_rms
        rt_volume *= level_ratio
        print(f"  Auto-level: movie_rms={mv_rms:.4f}, rt_rms={rt_rms:.4f}, ratio={level_ratio:.3f}", file=sys.stderr)
        print(f"  Adjusted RT volume: {rt_volume:.4f}", file=sys.stderr)

    min_gain = float(np.min(smoothed)) if HAS_NUMPY else min(smoothed)
    ducked_count = int(np.sum(smoothed < 0.99)) if HAS_NUMPY else sum(1 for s in smoothed if s < 0.99)
    print(f"  Envelope: min gain={min_gain:.6f}, ducked windows={ducked_count}/{len(smoothed)}", file=sys.stderr)

    # =========================================================================
    # APPLY DUCKING + MIX
    # =========================================================================
    if HAS_NUMPY:
        print("  Applying ducking (numpy)...", file=sys.stderr)

        # Process in chunks to avoid OOM on large files (e.g., 7.1 TrueHD)
        chunk_frames = mv_rate * 60
        out_dtype = np.int16 if mv_sw == 2 else np.int32

        # Pre-scale RiffTrax (mono, ~1.4GB for float32)
        rt_mono = rt_samples[:rt_frames * rt_channels].astype(np.float32)
        if mv_sw != rt_sw:
            rt_mono = rt_mono / rt_max * mv_max * rt_volume
        else:
            rt_mono = rt_mono * rt_volume

        # Free the int16 RT copy
        del rt_samples

        with open(output_wav, "wb") as f_out:
            total_chunks = (mv_frames + chunk_frames - 1) // chunk_frames
            for chunk_idx in range(total_chunks):
                start_frame = chunk_idx * chunk_frames
                end_frame = min(start_frame + chunk_frames, mv_frames)
                n_frames = end_frame - start_frame

                # Extract chunk from flat int16 array
                start_sample = start_frame * mv_channels
                end_sample = end_frame * mv_channels
                chunk = mv_samples[start_sample:end_sample].astype(np.float32).reshape(n_frames, mv_channels)

                # Compute envelope for this chunk's frames
                start_win = start_frame // analysis_window
                end_win = min(end_frame // analysis_window + 1, len(smoothed))
                chunk_envelope = np.repeat(smoothed[start_win:end_win], analysis_window)
                # Trim to exact chunk size
                offset = start_frame - start_win * analysis_window
                chunk_envelope = chunk_envelope[offset:offset + n_frames]
                if len(chunk_envelope) < n_frames:
                    chunk_envelope = np.pad(chunk_envelope, (0, n_frames - len(chunk_envelope)),
                                            constant_values=chunk_envelope[-1] if len(chunk_envelope) > 0 else 1.0)

                # Apply per-channel ducking
                for ch in range(mv_channels):
                    cd = channel_duck[ch]
                    if cd > 0:
                        chunk[:, ch] *= chunk_envelope ** cd

                # Mix RiffTrax into center
                rt_start = start_frame * rt_channels
                rt_end = min(end_frame * rt_channels, len(rt_mono))
                if rt_start < len(rt_mono):
                    rt_chunk = rt_mono[rt_start:rt_end]
                    mix_len = min(len(rt_chunk), n_frames)
                    if center_idx >= 0:
                        chunk[:mix_len, center_idx] += rt_chunk[:mix_len]
                    else:
                        chunk[:mix_len, 0] += rt_chunk[:mix_len] / 2
                        chunk[:mix_len, 1] += rt_chunk[:mix_len] / 2

                # Clip and write
                np.clip(chunk, -mv_max, mv_max, out=chunk)
                f_out.write(chunk.astype(out_dtype).tobytes())

                pct = (chunk_idx + 1) / total_chunks * 100
                print(f"\r  Processing: {pct:.0f}%", end="", file=sys.stderr)

        print("\r  Processing: 100%   ", file=sys.stderr)

    else:
        # Pure Python fallback
        total_mv_samples = len(mv_samples)
        total_rt_samples = len(rt_samples)
        progress_interval = max(1, mv_frames // 20)

        for frame in range(mv_frames):
            if frame % progress_interval == 0:
                print(f"\r  Processing: {frame * 100 // mv_frames}%", end="", file=sys.stderr)

            w = min(frame // analysis_window, len(smoothed) - 1)
            base_gain = smoothed[w]

            for ch in range(mv_channels):
                idx = frame * mv_channels + ch
                if idx >= total_mv_samples: break
                if base_gain < 1.0 and channel_duck[ch] > 0:
                    mv_samples[idx] = int(mv_samples[idx] * (base_gain ** channel_duck[ch]))
                    
            rt_frame = frame * rt_channels
            if rt_frame < total_rt_samples:
                rt_val = rt_samples[rt_frame]
                rt_scaled = int(float(rt_val) / rt_max * mv_max * rt_volume) if mv_sw != rt_sw else int(rt_val * rt_volume)
                if center_idx >= 0:
                    c_idx = frame * mv_channels + center_idx
                    if c_idx < total_mv_samples:
                        mv_samples[c_idx] = max(int(-mv_max), min(int(mv_max), mv_samples[c_idx] + rt_scaled))
                else:
                    for ch in range(mv_channels):
                        c_idx = frame * mv_channels + ch
                        if c_idx < total_mv_samples:
                            mv_samples[c_idx] = max(int(-mv_max), min(int(mv_max), mv_samples[c_idx] + rt_scaled // 2))

        print("\r  Processing: 100%   ", file=sys.stderr)

        import array as arr
        if isinstance(mv_samples, arr.array):
            out_data = mv_samples.tobytes()
        else:
            fmt = 'h' if mv_sw == 2 else 'i'
            out_data = struct.pack(f"<{len(mv_samples)}{fmt}", *mv_samples)

        # Write raw PCM (no header)
        with open(output_wav, "wb") as f:
            f.write(out_data)

    print(f"  Output: {output_wav}", file=sys.stderr)

if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("Usage: rifftrax_helper.py <parse|silence|duck> [args...]")
        sys.exit(1)

    cmd = sys.argv[1]

    if cmd == "parse":
        result = parse_sync_file(sys.argv[2])
        print(json.dumps(result, indent=2))

    elif cmd == "silence":
        silence_disembaudio(
            sys.argv[2], sys.argv[3],
            json.loads(sys.argv[4]),
            float(sys.argv[5]) if len(sys.argv) > 5 else 3.0,
            float(sys.argv[6]) if len(sys.argv) > 6 else 0.15,
        )

    elif cmd == "duck":
        # duck <movie_raw> <rifftrax_wav> <output_raw> <duck_target_db>
        #      <rt_volume> <fade_ms> <center_duck> <lr_duck> <surround_duck> <lfe_duck>
        #      <channels> <sample_rate> <hold_ms>
        duck_and_mix(
            sys.argv[2], sys.argv[3], sys.argv[4],
            duck_target_db=float(sys.argv[5]) if len(sys.argv) > 5 else -18.0,
            rt_volume=float(sys.argv[6]) if len(sys.argv) > 6 else 0.8,
            fade_ms=float(sys.argv[7]) if len(sys.argv) > 7 else 150.0,
            center_duck=float(sys.argv[8]) if len(sys.argv) > 8 else 1.0,
            lr_duck=float(sys.argv[9]) if len(sys.argv) > 9 else 0.5,
            surround_duck=float(sys.argv[10]) if len(sys.argv) > 10 else 0.3,
            lfe_duck=float(sys.argv[11]) if len(sys.argv) > 11 else 0.0,
            mv_channels_override=int(sys.argv[12]) if len(sys.argv) > 12 else None,
            mv_rate_override=int(sys.argv[13]) if len(sys.argv) > 13 else None,
            hold_ms=float(sys.argv[14]) if len(sys.argv) > 14 else 500.0,
        )
    else:
        print(f"Unknown command: {cmd}")
        sys.exit(1)
PYTHON_HELPER

# =============================================================================
# STEP 1: PARSE DISEMBAUDIO SYNC FILE
# =============================================================================
RIFFTRAX_TIMESTAMPS_JSON="[]"
DISEMBAUDIO_ENABLED=false
TOTAL_STEPS=9

if [[ -n "$DISEMBAUDIO_FILE" ]]; then
    step "1/${TOTAL_STEPS} — Parsing Disembaudio sync file"

    PARSE_OUTPUT=$(python3 "$WORK_DIR/rifftrax_helper.py" parse "$DISEMBAUDIO_FILE")
    detail "Parse output: $PARSE_OUTPUT"

    NUM_LINES=$(echo "$PARSE_OUTPUT" | python3 -c "import sys,json; print(json.load(sys.stdin)['num_lines'])")
    RIFFTRAX_TIMESTAMPS_JSON=$(echo "$PARSE_OUTPUT" | python3 -c "
import sys, json; print(json.dumps(json.load(sys.stdin)['rifftrax_timestamps']))
")

    info "Found $NUM_LINES Disembaudio sync lines"

    # If --rt-start is set, the Disembaudio timestamps need to be adjusted
    # because we're trimming the front of the MP3. Shift all timestamps back
    # by the trim amount.
    if [[ -n "$RT_START" ]]; then
        RIFFTRAX_TIMESTAMPS_JSON=$(python3 -c "
import sys, json
timestamps = json.loads('$RIFFTRAX_TIMESTAMPS_JSON')
trim = float('$RT_START')
adjusted = [t - trim for t in timestamps if t > trim]
print(json.dumps(adjusted))
")
        ADJUSTED_COUNT=$(python3 -c "import json; print(len(json.loads('$RIFFTRAX_TIMESTAMPS_JSON')))")
        info "Adjusted $ADJUSTED_COUNT Disembaudio timestamps for --rt-start trim (shifted by -${RT_START}s)"
    fi

    if ! $SKIP_DISEMBAUDIO && [[ "$NUM_LINES" -gt 0 ]]; then
        DISEMBAUDIO_ENABLED=true
        info "Disembaudio auto-silencing: enabled"
    fi
else
    step "1/${TOTAL_STEPS} — No sync file provided, skipping"
fi

step "2/${TOTAL_STEPS} — Sync: rt-start=${RT_START:-none}, movie-start=${SYNC_OFFSET}s"

# =============================================================================
# STEP 3: PROBE MOVIE AUDIO
# =============================================================================
step "3/${TOTAL_STEPS} — Probing movie audio"

AUDIO_INFO=$(ffprobe -v quiet -print_format json -show_streams -select_streams a "$MOVIE_FILE")

NUM_AUDIO=$(echo "$AUDIO_INFO" | python3 -c "
import sys, json; print(len(json.load(sys.stdin).get('streams', [])))
")

[[ "$NUM_AUDIO" -eq 0 ]] && { error "No audio streams in $MOVIE_FILE"; exit 1; }

if [[ -z "$AUDIO_TRACK" ]]; then
    AUDIO_TRACK=$(echo "$AUDIO_INFO" | python3 -c "
import sys, json
streams = json.load(sys.stdin).get('streams', [])
for s in streams:
    if s.get('channels', 0) >= 6:
        print(s['index']); sys.exit(0)
if streams: print(streams[0]['index'])
" 2>/dev/null || echo "")
    [[ -z "$AUDIO_TRACK" ]] && { error "Could not detect audio track"; exit 1; }
    info "Auto-detected audio stream index: $AUDIO_TRACK"
fi

TRACK_INFO=$(echo "$AUDIO_INFO" | python3 -c "
import sys, json
target = int(sys.argv[1])
for s in json.load(sys.stdin).get('streams', []):
    if s['index'] == target:
        print(f\"{s.get('codec_name','?')}|{s.get('channels',0)}|{s.get('channel_layout','?')}|{s.get('sample_rate','48000')}\")
        sys.exit(0)
print('NOT_FOUND')
" "$AUDIO_TRACK")

[[ "$TRACK_INFO" == "NOT_FOUND" ]] && { error "Stream $AUDIO_TRACK not found"; exit 1; }

IFS='|' read -r CODEC CHANNELS LAYOUT SAMPLE_RATE <<< "$TRACK_INFO"
info "Codec: $CODEC | Channels: $CHANNELS | Layout: $LAYOUT | Sample Rate: $SAMPLE_RATE"

if [[ "$CHANNELS" -ge 8 ]]; then
    LAYOUT_TYPE="7.1"; SPLIT_LAYOUT="7.1"
elif [[ "$CHANNELS" -ge 6 ]]; then
    LAYOUT_TYPE="5.1"; SPLIT_LAYOUT="5.1"
elif [[ "$CHANNELS" -ge 2 ]]; then
    LAYOUT_TYPE="stereo"; SPLIT_LAYOUT="stereo"
else
    error "Mono audio not supported"; exit 1
fi

info "Layout: $LAYOUT_TYPE"

# =============================================================================
# STEP 4: EXTRACT AUDIO
# =============================================================================
step "4/${TOTAL_STEPS} — Extracting audio from MKV"

MKV_TRACK_ID=$(mkvmerge -i "$MOVIE_FILE" 2>/dev/null \
    | grep -i "audio" | head -1 \
    | sed -n 's/.*Track ID \([0-9]*\).*/\1/p')

[[ -z "$MKV_TRACK_ID" ]] && { error "Could not find MKV audio track ID"; exit 1; }

case "$CODEC" in
    dts)      EXT="dts" ;;
    truehd)   EXT="thd" ;;
    ac3|eac3) EXT="ac3" ;;
    aac)      EXT="aac" ;;
    opus)     EXT="opus" ;;
    flac)     EXT="flac" ;;
    vorbis)   EXT="ogg" ;;
    *)        EXT="mka" ;;
esac

EXTRACTED_AUDIO="$WORK_DIR/movie_audio.$EXT"

if $DRY_RUN; then
    info "[DRY RUN] Would extract track $MKV_TRACK_ID"
else
    info "Extracting MKV track $MKV_TRACK_ID (.$EXT)"
    mkvextract "$MOVIE_FILE" tracks "${MKV_TRACK_ID}:${EXTRACTED_AUDIO}"
fi

# =============================================================================
# STEP 5: PREPARE RIFFTRAX (decode, silence Disembaudio, sync, normalize)
# =============================================================================
step "5/${TOTAL_STEPS} — Preparing RiffTrax track"

RIFFTRAX_RAW_WAV="$WORK_DIR/rifftrax_raw.wav"
RIFFTRAX_DESILENCED="$WORK_DIR/rifftrax_no_disembaudio.wav"
PREPPED_RIFFTRAX="$WORK_DIR/rifftrax_prepped.flac"

if $DRY_RUN; then
    info "[DRY RUN] Would decode, trim, silence Disembaudio, sync, normalize, compress"
else
    # Decode MP3 to WAV, applying trim if --rt-start is set
    if [[ -n "$RT_START" ]]; then
        info "Decoding RiffTrax to WAV (${SAMPLE_RATE}Hz), trimming first ${RT_START}s"

        # Save the intro (everything before the trim point)
        RIFFTRAX_INTRO="$WORK_DIR/rifftrax_intro.wav"
        ffmpeg -y -hide_banner -loglevel warning \
            -i "$RIFFTRAX_FILE" -t "$RT_START" \
            -ar "$SAMPLE_RATE" -ac 1 -c:a pcm_s16le \
            "$RIFFTRAX_INTRO"
        info "Saved RiffTrax intro (${RT_START}s) for appending to end"

        # Decode the rest (actual commentary), trim trailing silence
        ffmpeg -y -hide_banner -loglevel warning \
            -ss "$RT_START" -i "$RIFFTRAX_FILE" \
            -af "areverse,silenceremove=start_periods=1:start_duration=0.5:start_threshold=-50dB,areverse" \
            -ar "$SAMPLE_RATE" -ac 1 -c:a pcm_s16le \
            "$RIFFTRAX_RAW_WAV"

        # Append the intro to the end of the commentary with a 2s gap
        RIFFTRAX_WITH_INTRO="$WORK_DIR/rifftrax_with_intro.wav"
        info "Appending intro to end of RiffTrax track (0.5s gap)..."
        ffmpeg -y -hide_banner -loglevel warning \
            -i "$RIFFTRAX_RAW_WAV" \
            -i "$RIFFTRAX_INTRO" \
            -f lavfi -t 0.5 -i "anullsrc=r=${SAMPLE_RATE}:cl=mono" \
            -filter_complex "[0:a][2:a][1:a]concat=n=3:v=0:a=1[out]" \
            -map "[out]" -c:a pcm_s16le \
            "$RIFFTRAX_WITH_INTRO"

        if [[ -f "$RIFFTRAX_WITH_INTRO" ]]; then
            mv "$RIFFTRAX_WITH_INTRO" "$RIFFTRAX_RAW_WAV"
            info "Intro appended to end of RiffTrax"
        else
            warn "Failed to append intro, continuing without it"
        fi
    else
        info "Decoding RiffTrax to WAV (${SAMPLE_RATE}Hz)"
        ffmpeg -y -hide_banner -loglevel warning \
            -i "$RIFFTRAX_FILE" \
            -ar "$SAMPLE_RATE" -ac 1 -c:a pcm_s16le \
            "$RIFFTRAX_RAW_WAV"
    fi

    # Silence Disembaudio (timestamps already adjusted for trim in step 1)
    if $DISEMBAUDIO_ENABLED; then
        info "Auto-silencing Disembaudio..."
        python3 "$WORK_DIR/rifftrax_helper.py" silence \
            "$RIFFTRAX_RAW_WAV" \
            "$RIFFTRAX_DESILENCED" \
            "$RIFFTRAX_TIMESTAMPS_JSON" \
            "$DISEMBAUDIO_SEARCH_WINDOW" \
            "$DISEMBAUDIO_SILENCE_PAD"
        RT_SOURCE="$RIFFTRAX_DESILENCED"
    else
        RT_SOURCE="$RIFFTRAX_RAW_WAV"
    fi

    # Build ffmpeg filter: prepend silence for movie sync + normalize + compress
    if (( $(echo "$SYNC_OFFSET > 0" | bc -l) )); then
        info "Prepending ${SYNC_OFFSET}s silence (movie start point)"
        RT_INPUTS="-f lavfi -t $SYNC_OFFSET -i anullsrc=r=${SAMPLE_RATE}:cl=mono -i $RT_SOURCE"
        RT_FILTER="[0:a][1:a]concat=n=2:v=0:a=1[synced]"
    else
        RT_INPUTS="-i $RT_SOURCE"
        RT_FILTER="[0:a]acopy[synced]"
    fi

    CURRENT="[synced]"

    if $NORMALIZE_RIFFTRAX; then
        RT_FILTER+=";${CURRENT}loudnorm=I=-23:TP=-1.5:LRA=11[normed]"
        CURRENT="[normed]"
    fi

    if $COMPRESS_RIFFTRAX; then
        RT_FILTER+=";${CURRENT}acompressor=threshold=${COMPRESS_THRESHOLD}dB:ratio=${COMPRESS_RATIO}:attack=5:release=50:makeup=2dB[comp]"
        CURRENT="[comp]"
    fi

    RT_FILTER+=";${CURRENT}aformat=sample_rates=${SAMPLE_RATE}:channel_layouts=mono[gated_in]"
    # Noise gate: kills background hiss that loudnorm/compression amplifies.
    # This ensures the speech detector only triggers on actual talking.
    RT_FILTER+=";[gated_in]agate=threshold=0.01:range=0.001:attack=5:release=50[rtfinal]"

    info "Processing (normalize=$NORMALIZE_RIFFTRAX, compress=$COMPRESS_RIFFTRAX)"
    eval ffmpeg -y -hide_banner -loglevel warning $RT_INPUTS \
        -filter_complex "\"${RT_FILTER}\"" \
        -map "\"[rtfinal]\"" -c:a flac "\"${PREPPED_RIFFTRAX}\""

    info "RiffTrax prepared: $PREPPED_RIFFTRAX"
fi

# =============================================================================
# STEP 6: DECODE MOVIE AUDIO TO WAV
# =============================================================================
step "6/${TOTAL_STEPS} — Decoding movie audio to WAV"

DECODED_AUDIO="$WORK_DIR/movie_audio_decoded.raw"

if $DRY_RUN; then
    info "[DRY RUN] Would decode movie audio to raw PCM"
else
    PREVIEW_ARGS=""
    if [[ -n "$PREVIEW_START" ]]; then
        PREVIEW_ARGS="-ss $PREVIEW_START -t $PREVIEW_DURATION"
        info "Preview: extracting ${PREVIEW_DURATION}s from ${PREVIEW_START}s"
    fi
    ffmpeg -y -hide_banner -loglevel warning \
        $PREVIEW_ARGS \
        -i "$EXTRACTED_AUDIO" \
        -f s16le -acodec pcm_s16le -ar "$SAMPLE_RATE" \
        "$DECODED_AUDIO"
    info "Decoded: $DECODED_AUDIO (raw s16le, ${CHANNELS}ch, ${SAMPLE_RATE}Hz)"

    # Also trim the prepped RiffTrax to match the preview window
    if [[ -n "$PREVIEW_START" ]]; then
        PREPPED_RT_TRIMMED="$WORK_DIR/rifftrax_prepped_preview.flac"
        ffmpeg -y -hide_banner -loglevel warning \
            -ss "$PREVIEW_START" -t "$PREVIEW_DURATION" \
            -i "$PREPPED_RIFFTRAX" \
            -c:a flac "$PREPPED_RT_TRIMMED"
        # Verify the trimmed file has content
        TRIMMED_DUR=$(ffprobe -v quiet -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$PREPPED_RT_TRIMMED" 2>/dev/null || echo "0")
        info "RiffTrax trimmed to match preview window (${TRIMMED_DUR}s)"
        if (( $(echo "$TRIMMED_DUR < 1" | bc -l) )); then
            warn "Preview RiffTrax trim produced very short/empty file — commentary may be missing"
        fi
        PREPPED_RIFFTRAX="$PREPPED_RT_TRIMMED"
    fi
fi

# =============================================================================
# STEP 7: LEVEL-BASED DUCKING + MIX (Python)
# =============================================================================
step "7/${TOTAL_STEPS} — Level-based ducking and mixing"

# Duck target: how quiet the movie gets when RiffTrax is talking (in dB)
# -18dB is a good starting point. Lower = quieter movie during jokes.

DUCKED_AUDIO="$WORK_DIR/ducked_audio.raw"
DUCKED_FLAC="$WORK_DIR/ducked_audio.flac"

if $DRY_RUN; then
    info "[DRY RUN] Would apply level-based ducking"
    info "  Duck target: ${DUCK_TARGET_DB}dB"
    info "  RiffTrax volume: ${RIFFTRAX_WEIGHT}"
    info "  Per-channel: center=1.0 lr=0.5 surround=0.3 lfe=0.0"
else
    info "Applying level-based ducking (this may take a while)..."
    info "  Target: movie drops to ${DUCK_TARGET_DB}dB during commentary"

    # Python's wave module needs WAV, not FLAC
    PREPPED_RT_WAV="$WORK_DIR/rifftrax_prepped_for_duck.wav"
    ffmpeg -y -hide_banner -loglevel warning \
        -i "$PREPPED_RIFFTRAX" \
        -c:a pcm_s16le "$PREPPED_RT_WAV"

    python3 "$WORK_DIR/rifftrax_helper.py" duck \
        "$DECODED_AUDIO" \
        "$PREPPED_RT_WAV" \
        "$DUCKED_AUDIO" \
        "$DUCK_TARGET_DB" \
        "$RIFFTRAX_WEIGHT" \
        "150" \
        "1.0" "0.5" "0.3" "0.0" \
        "$CHANNELS" "$SAMPLE_RATE" \
        "$HOLD_MS"

    # Convert raw PCM output to FLAC for space
    info "Compressing ducked audio to FLAC..."
    ffmpeg -y -hide_banner -loglevel warning \
        -f s16le -ar "$SAMPLE_RATE" -ac "$CHANNELS" \
        -i "$DUCKED_AUDIO" \
        -c:a flac "$DUCKED_FLAC"

    # Clean up the large WAV
    rm -f "$DUCKED_AUDIO"
    DUCKED_AUDIO="$DUCKED_FLAC"

    info "Ducked audio: $DUCKED_AUDIO"
fi

# =============================================================================
# STEP 8: RE-ENCODE AUDIO TO ORIGINAL CODEC
# =============================================================================
step "8/${TOTAL_STEPS} — Re-encoding audio"

FINAL_AUDIO="$DUCKED_AUDIO"

if ! $DRY_RUN; then
    # Determine target codec and ffmpeg encoding params
    ENCODE_CODEC=""
    ENCODE_EXT=""
    ENCODE_OPTS=""

    # Use --audio-codec override if set, otherwise match original
    TARGET_CODEC="${OUTPUT_CODEC:-$CODEC}"

    case "$TARGET_CODEC" in
        opus)
            ENCODE_CODEC="libopus"
            ENCODE_EXT="opus"
            ENCODE_OPTS="-b:a 384k -vbr on -mapping_family 1"
            ;;
        aac)
            ENCODE_CODEC="aac"
            ENCODE_EXT="aac"
            ENCODE_OPTS="-b:a 384k"
            ;;
        ac3)
            ENCODE_CODEC="ac3"
            ENCODE_EXT="ac3"
            ENCODE_OPTS="-b:a 640k"
            ;;
        eac3)
            ENCODE_CODEC="eac3"
            ENCODE_EXT="eac3"
            ENCODE_OPTS="-b:a 768k"
            ;;
        vorbis)
            ENCODE_CODEC="libvorbis"
            ENCODE_EXT="ogg"
            ENCODE_OPTS="-q:a 6"
            ;;
        flac)
            ENCODE_CODEC="flac"
            ENCODE_EXT="flac"
            ENCODE_OPTS=""
            ;;
        dts|truehd)
            if [[ -n "$OUTPUT_CODEC" ]]; then
                error "Cannot encode to $OUTPUT_CODEC (licensed codec). Use opus, aac, ac3, eac3, flac, or vorbis."
                exit 1
            fi
            warn "Cannot encode to $CODEC (licensed codec). Falling back to Opus."
            ENCODE_CODEC="libopus"
            ENCODE_EXT="opus"
            ENCODE_OPTS="-b:a 384k -vbr on -mapping_family 1"
            ;;
        *)
            error "Unknown audio codec '$TARGET_CODEC'. Use opus, aac, ac3, eac3, flac, or vorbis."
            exit 1
            ;;
    esac

    if [[ -n "$OUTPUT_CODEC" && -n "$ENCODE_CODEC" ]]; then
        info "Output codec: $TARGET_CODEC (user override)"
    fi

    if [[ -n "$ENCODE_CODEC" ]]; then
        ENCODED_AUDIO="$WORK_DIR/final_audio.${ENCODE_EXT}"
        info "Encoding to $ENCODE_CODEC ($ENCODE_EXT)..."
        ffmpeg -y -hide_banner -loglevel warning \
            -i "$DUCKED_AUDIO" \
            -c:a "$ENCODE_CODEC" $ENCODE_OPTS \
            "$ENCODED_AUDIO"

        if [[ -f "$ENCODED_AUDIO" ]]; then
            FINAL_AUDIO="$ENCODED_AUDIO"
            ORIG_KB=$(($(stat -f%z "$DUCKED_AUDIO" 2>/dev/null || stat -c%s "$DUCKED_AUDIO" 2>/dev/null) / 1024))
            NEW_KB=$(($(stat -f%z "$ENCODED_AUDIO" 2>/dev/null || stat -c%s "$ENCODED_AUDIO" 2>/dev/null) / 1024))
            info "Encoded: ${ORIG_KB}KB (FLAC) → ${NEW_KB}KB ($ENCODE_EXT)"
        else
            warn "Encoding failed, falling back to FLAC"
        fi
    fi
fi

# =============================================================================
# STEP 9: MUX INTO MKV
# =============================================================================
step "9/${TOTAL_STEPS} — Muxing final MKV"

if $DRY_RUN; then
    info "[DRY RUN] Would create: $OUTPUT_FILE"
    info "[DRY RUN] Complete."
else
    OUT_INFO=$(ffprobe -v quiet -print_format json -show_streams -select_streams a "$FINAL_AUDIO")
    OUT_CH=$(echo "$OUT_INFO" | python3 -c "
import sys, json
s = json.load(sys.stdin)['streams'][0]
print(f\"{s.get('channels','?')}ch {s.get('channel_layout','?')} {s.get('codec_name','?')}\")
")
    info "Output audio: $OUT_CH"

    if [[ -n "$PREVIEW_START" ]]; then
        # Preview mode: use ffmpeg to extract video segment + mux audio
        info "Preview mode: extracting video from ${PREVIEW_START}s (${PREVIEW_DURATION}s)"
        ffmpeg -y -hide_banner -loglevel warning \
            -ss "$PREVIEW_START" -t "$PREVIEW_DURATION" -i "$MOVIE_FILE" \
            -i "$FINAL_AUDIO" \
            -map 0:v -map 1:a \
            -c:v copy -c:a copy \
            -avoid_negative_ts make_zero \
            "$OUTPUT_FILE"
    else
        mkvmerge -o "$OUTPUT_FILE" \
            --no-audio "$MOVIE_FILE" \
            --language 0:eng --track-name "0:Surround + RiffTrax" \
            "$FINAL_AUDIO"
    fi

    info "Output: $OUTPUT_FILE"

    ORIG_SIZE=$(stat -f%z "$MOVIE_FILE" 2>/dev/null || stat -c%s "$MOVIE_FILE" 2>/dev/null)
    NEW_SIZE=$(stat -f%z "$OUTPUT_FILE" 2>/dev/null || stat -c%s "$OUTPUT_FILE" 2>/dev/null)
    info "Size: $((ORIG_SIZE / 1048576))MB → $((NEW_SIZE / 1048576))MB"
fi

# =============================================================================
# DONE
# =============================================================================
echo ""
echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${GREEN}${BOLD}  Done! Enjoy the movie.${NC}"
echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""
if ! $DRY_RUN; then
    echo -e "  Output: ${BOLD}$OUTPUT_FILE${NC}"
fi
echo ""
[[ -n "$RT_START" ]] && echo "  RT trim point:   ${RT_START}s (intro removed)"
echo "  Movie start:     ${SYNC_OFFSET}s (silence prepended)"
$DISEMBAUDIO_ENABLED && echo "  Disembaudio:     auto-silenced (${NUM_LINES:-0} lines)"
echo ""
echo "  Ducking:"
echo "    Duck target:     ${DUCK_TARGET_DB}dB"
echo "    Hold time:       ${HOLD_MS}ms"
echo "    RiffTrax weight: $RIFFTRAX_WEIGHT"
echo "    Per-channel:     center=1.0  L/R=0.5  surround=0.3  LFE=0.0"
echo ""
