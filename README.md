# Automated RiffTrax Surround Sound Muxer

Automatically mux [RiffTrax](https://www.rifftrax.com/) MP3 commentary tracks
into surround sound movie files, preserving the original 5.1/7.1 audio mix.

## DISCLAIMER!

This script was VERY heavily vibe-coded, using [Claude.ai](https://claude.ai/)
as evidenced by the em-dashes.  Still don't know why AI loves those so much.
Generally speaking, I'm not a fan of vibe-coding but seeing as how this was
a personal project that kinda spiraled out of control and not meant for
anything serious, I made an exception.  But if you have any issues with
vibe-coded stuff, this script isn't for you.

## The Problem

RiffTrax sells MP3 commentary tracks that you sync up with your own copy of
a movie. The traditional approach is to either play the MP3 alongside the movie
(fiddly, easy to lose sync) or to use Audacity to manually mix it in (tedious,
and uniform ducking flattens the surround experience into a mushy mess).  And
RiffTrax files found out on the [high seas](https://www.rifftrax.com/donate)
always have the RiffTrax track muxed in with the movie audio, but flattened to
2.0.  I don't know about anyone else, but I have 7.1 audio equipment for
a _reason_.

## What This Does

`rifftrax_mux.sh` takes your movie file and a RiffTrax MP3 and produces a new
MKV with the commentary intelligently mixed into the surround audio:

- **Smart ducking**: When the RiffTrax guys are talking, the movie audio drops
  to a consistent level — whether it's a quiet dialogue scene or a massive
  explosion. When they stop, it comes right back.
- **Per-channel awareness**: The center channel (where movie dialogue lives)
  gets the most reduction. Front L/R get moderate reduction. Surrounds stay
  more present to keep the immersive feel. LFE (subwoofer) is untouched.
- **Disembaudio silencing**: If you have the RiffTrax sync text file, the
  script silences Disembaudio's lines (the robot voice that reads on-screen
  text for sync purposes). Requires accurate RiffTrax timestamps — see
  [Disembaudio Silencing](#disembaudio-silencing) below.
- **Auto-level matching**: Measures the loudness of both the movie and
  commentary and adjusts automatically, so the mix sounds right regardless of
  how your movie was encoded or mastered.
- **Codec matching**: Re-encodes the final audio to match the original codec
  (Opus, AAC, AC3, etc.) so file sizes stay reasonable.
- **Intro preservation**: The RiffTrax intro jingle/banter that gets trimmed
  from the front is automatically appended after the commentary ends.  No real
  reason for this other than the fact you paid for the whole MP3 file, you may
  as well get to hear it.

## Requirements

- [ffmpeg](https://ffmpeg.org/download.html) (with ffprobe)
- [MKVToolNix](https://mkvtoolnix.download/) (mkvmerge + mkvextract)
- Python 3 (standard library only, no pip installs required)
- bash
- [numpy](https://numpy.org/) (optional, but **highly recommended** — speeds up
  audio processing from ~6 minutes to ~60 seconds)

### macOS

```bash
brew install ffmpeg mkvtoolnix python3
pip3 install numpy
```

### Linux (Debian/Ubuntu)

```bash
sudo apt install ffmpeg mkvtoolnix python3 python3-numpy
```

## Quick Start

```bash
chmod +x rifftrax_mux.sh

./rifftrax_mux.sh movie.mkv rifftrax.mp3
```

The script will prompt you for two things:

1. **RiffTrax trim point** — Listen to the RiffTrax MP3 and find where they say
   something like "1, 2, 3...pause".  Everything before this (the jingle,
   introductions) is trimmed from the front and moved to the end. Enter the
   timestamp (e.g., `2:38`). Enter `0` to skip trimming.

2. **Movie start point** — Where in the movie the RiffTrax instructions say to
   hit play (e.g., "when the New Line Cinema logo fades"). Watch the first
   minute of your movie and note the timestamp (e.g., `0:17`). Enter `0` if
   commentary should start at the very beginning.

Output: `movie_riffed.mkv` in the same directory as the input.

## Disembaudio Silencing

### Wait, What's a "Disembaudio"?

Disembaudio is a robot character in RiffTrax who reads on-screen text aloud at
specific moments to help you verify your sync. Lines like "Your brother's soul
is mine" _(I was working on the 1995 masterpiece "Mortal Kombat" as a test case
for this script)_ timed to match audio and/or subtitle text in the movie.
They're useful for syncing but annoying in a pre-synced mux. It usually ends up
with a really jarring robot voice coming out of nowhere.

### How It Works

The `-d` flag with the sync text file silences Disembaudio lines by muting
a fixed window at each RiffTrax timestamp. For each timestamp, the script
silences from `(timestamp - de-pad)` to `(timestamp + de-search + de-pad)`
with smooth 30ms fades on each edge. Default: 3s window + 0.15s padding.

### Important: Verify Your Timestamps

The RiffTrax-provided timestamps are approximate (they say so in the file:
"all times are approximate and should be used simply as a guide"). The script
silences a window starting at each RiffTrax timestamp, so **the RiffTrax column
in the txt file must be accurate** for clean results.

To verify and correct timestamps:

1. Open the RiffTrax MP3 in any audio player
2. For each Disembaudio line, skip to the time listed in the RiffTrax column
3. If the line doesn't start there, note when it actually starts
4. Update the RiffTrax column with the corrected time (within ~0.5s is fine)

The Bluray/DVD column doesn't need to be accurate — it's only used for sync
offset calculation, not silencing.

### Usage

```bash
# Basic — uses sync file with default 3s silence window
./rifftrax_mux.sh -d sync_file.txt movie.mkv rifftrax.mp3

# If the start of Disembaudio lines are leaking, increase padding
./rifftrax_mux.sh -d sync_file.txt --de-pad 0.75 movie.mkv rifftrax.mp3

# For longer Disembaudio lines, increase the silence window
./rifftrax_mux.sh -d sync_file.txt --de-search 4.0 movie.mkv rifftrax.mp3
```

## Fully Automated (No Prompts)

Pass all values as flags for scripting or batch processing:

```bash
./rifftrax_mux.sh \
  -d sync_file.txt \
  --rt-start 2:38 \
  --movie-start 0:17 \
  movie.mkv rifftrax.mp3
```

## Tuning the Mix

The two flags you'll use most:

### `--duck-target` (default: -18)

How much to reduce the movie audio when commentary is playing, in decibels.
Lower numbers = quieter movie during jokes.

| Value | Effect |
|-------|--------|
| `-6`  | Gentle — movie is noticeably quieter but still present |
| `-12` | Moderate — movie is clearly reduced, commentary is dominant |
| `-18` | Aggressive — movie is very quiet during jokes (default) |
| `-24` | Heavy — movie is barely audible during jokes |

```bash
./rifftrax_mux.sh --duck-target -12 movie.mkv rifftrax.mp3
```

### `--rifftrax-weight` (default: 0.8)

Volume multiplier for the commentary track (0.0 to 1.0). This is applied after
automatic level matching, so it's a relative adjustment — "make the guys a bit
louder or quieter."

```bash
# Commentary a bit quieter
./rifftrax_mux.sh --rifftrax-weight 0.6 movie.mkv rifftrax.mp3
```

### `--hold` (default: 500)

How long (in milliseconds) the duck stays engaged after speech stops, before
starting to release. Increase this if the movie audio is coming back too
quickly during rapid-fire bits.

```bash
# For movies with lots of quick one-liners
./rifftrax_mux.sh --hold 1000 movie.mkv rifftrax.mp3
```

### `--audio-codec` (default: match original)

Override the output audio codec instead of matching the original. Useful when
your source is DTS/TrueHD and you want something specific.

```bash
# Force AAC output regardless of source codec
./rifftrax_mux.sh --audio-codec aac movie.mkv rifftrax.mp3
```

### `--preview` (quick test)

Process only a segment of the movie for quick evaluation before committing to
a full run.

```bash
# 5 minutes starting at 45:00
./rifftrax_mux.sh --preview 45:00 movie.mkv rifftrax.mp3

# 10 minutes starting at 1:15:00 with heavy ducking
./rifftrax_mux.sh --preview 1:15:00,10:00 --duck-target -24 movie.mkv rifftrax.mp3
```

## How Ducking Works

Traditional audio ducking uses compression ratios — "reduce the volume by a 3:1
ratio when the commentary is loud." The problem is that a 3:1 ratio barely
touches a loud action scene but over-ducks a quiet dialogue scene.

This script uses **level-based ducking** instead. When the RiffTrax guys are
talking, the movie audio is reduced **to** a target level, regardless of how
loud or quiet the movie currently is. A whispered conversation and a jet
explosion both drop to the same comfortable background level. When they stop
talking, the movie returns to full volume with a smooth 150ms fade.

The reduction is applied per-channel:
- **Center** (movie dialogue): Full reduction
- **Front L/R**: 50% of the dB reduction
- **Surrounds**: 30% of the dB reduction
- **LFE** (subwoofer): No reduction

This means during a fight scene with commentary, you lose the movie's dialogue
but keep the surround explosions and bass rumble. The RiffTrax commentary sits
clearly in the center channel where the movie dialogue used to be.

I tested this with "Top Gun: Maverick" where it's crazy loud in parts and
regular ol' dialogue in others and it worked like a champ.

## All Options

```
Usage: rifftrax_mux.sh [OPTIONS] <movie_file> <rifftrax_mp3>

Required:
  <movie_file>          MKV file with surround audio
  <rifftrax_mp3>        RiffTrax MP3 commentary file

Sync & Timing:
  -d, --disembaudio FILE  Sync text file (silences Disembaudio lines)
  --rt-start TIME         Where commentary begins in the MP3 (e.g., 2:38)
  --movie-start TIME      Where to start in the movie (e.g., 0:17)
  -s, --sync SECONDS      Manual sync override (seconds of silence to prepend)
  --skip-disembaudio      Use sync file but don't silence Disembaudio
  --de-search N           Silence duration after each timestamp (default: 3.0s)
  --de-pad N              Extra padding before/after silence (default: 0.15s)

Ducking:
  --duck-target N         Movie dB during commentary (default: -18)
  --hold MS               Hold time after speech before duck releases (default: 500)
  --rifftrax-weight N     Commentary volume 0.0-1.0 (default: 0.8)

RiffTrax Processing:
  --no-normalize          Skip loudness normalization
  --no-compress           Skip dynamic compression
  --compress-ratio N      Compression ratio (default: 3)
  --compress-thresh N     Compression threshold in dB (default: -20)

Output:
  -o, --output FILE       Output filename (default: <input>_riffed.mkv)
  -t, --track N           Audio track index (default: auto-detect surround)
  --audio-codec CODEC     Output audio codec: opus, aac, ac3, eac3, flac, vorbis
                            (default: match original, DTS/TrueHD fall back to opus)

Misc:
  --preview START[,DUR]   Process only a segment for quick testing (default: 5:00)
  --dry-run               Show what would happen without doing it
  --keep-temp             Preserve temporary files for debugging
  --work-dir DIR          Custom temp directory
  -v, --verbose           Verbose output
  -h, --help              Show help
```

All time values accept multiple formats: `158`, `2:38`, `0:02:38`.

## Examples

### Basic usage with all the trimmings
```bash
./rifftrax_mux.sh \
  -d MortalKombat_RiffTraxReadme.txt \
  --rt-start 2:38 \
  --movie-start 0:17 \
  --duck-target -18 \
  "Mortal Kombat (1995).mkv" \
  MortalKombat_RiffTrax.mp3
```

### Loud action movie (heavy ducking, longer hold)
```bash
./rifftrax_mux.sh \
  -d sync.txt \
  --rt-start 2:10 \
  --movie-start 0:05 \
  --duck-target -24 \
  --hold 750 \
  --audio-codec opus \
  movie.mkv rifftrax.mp3
```

### Gentle ducking for a dialogue-heavy movie
```bash
./rifftrax_mux.sh \
  --rt-start 3:05 \
  --movie-start 0:08 \
  --duck-target -9 \
  --rifftrax-weight 0.6 \
  movie.mkv rifftrax.mp3
```

### Quick preview before full processing
```bash
./rifftrax_mux.sh --preview 30:00 --duck-target -18 movie.mkv rifftrax.mp3
# Outputs movie_riffed_preview.mkv — check the mix, then run for real
```

### Quick test run (see what it would do)
```bash
./rifftrax_mux.sh --dry-run -d sync.txt movie.mkv rifftrax.mp3
```

### Keep temp files for debugging
```bash
./rifftrax_mux.sh --keep-temp movie.mkv rifftrax.mp3
# Temp files in /tmp/rifftrax_mux.XXXXXX.*/
# Play ducked_audio.flac directly to check mix before muxing
```

## Supported Formats

**Input movie**: MKV with 5.1, 7.1, or stereo audio (any codec ffmpeg can
decode, including TrueHD Atmos and DTS-HD MA)

**Input commentary**: MP3 (mono)

**Output**: MKV with audio re-encoded to match the original codec (override
with `--audio-codec`):
- Opus → Opus (384kbps)
- AAC → AAC (384kbps)
- AC3 → AC3 (640kbps)
- E-AC3 → E-AC3 (768kbps)
- FLAC → FLAC
- Vorbis → Vorbis
- DTS/TrueHD → Opus fallback (ffmpeg can't encode these)

## Troubleshooting

**Movie audio pumps during rapid-fire jokes**: Increase `--hold` (e.g., `--hold
1000`). Default 500ms is good for most content but fast bits may need more.

**Commentary too loud/quiet**: Adjust `--rifftrax-weight` (0.0-1.0).

**Movie not ducking enough**: Lower `--duck-target` (e.g., `-24`).

**Disembaudio lines leaking through**: First verify your RiffTrax timestamps
are accurate (listen to the MP3 and check each one). Then try increasing
`--de-pad` (e.g., `0.75`) to catch the start/end of lines, or `--de-search`
(e.g., `4.0`) for longer lines.

**Sync is off**: Adjust `--movie-start` by a few seconds. If commentary is
consistently early, increase the value; if late, decrease it.

**Output file too large**: Use `--audio-codec opus` or `--audio-codec aac` to
force a lossy codec.

**Step 7 is slow**: Install numpy (`pip3 install numpy`) for ~10x speedup. With
numpy, a 2-hour 5.1 movie processes in ~60 seconds. Without it, the pure Python
fallback takes 5-15 minutes. The script auto-detects numpy and tells you which
path it's using.

**Out of memory on large files**: 7.1 TrueHD can require significant RAM. If
the process gets killed, convert to FLAC first (`ffmpeg -i movie.mkv -c:v copy
-c:a flac movie_flac.mkv`) or add swap space.

## How It Works (Pipeline)

1. **Parse sync file** — Extract Disembaudio timestamps, adjust for trim offset
2. **Probe movie** — Detect audio codec, channels, layout, sample rate
3. **Extract audio** — Pull the audio track from the MKV
4. **Prepare RiffTrax** — Trim intro, silence Disembaudio, append intro to end,
   normalize, compress
5. **Decode movie audio** — Convert to raw PCM for processing
6. **Duck and mix** — Python engine: detect speech, build gain envelope, apply
   per-channel ducking, mix commentary into center channel
7. **Re-encode** — Encode back to original codec or whatever you may have
   specified with `--audio-codec`
8. **Mux** — Combine video + new audio into final MKV

## Credits

Built with the help of Claude (Anthropic). The level-based ducking approach,
auto-level matching, and Disembaudio silencing were developed through
extensive iterative testing.

## License

MIT
