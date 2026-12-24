# r3x

A shell-based video processing script that applies a frame-drag effect, optionally adds motion blur, encodes the resulting segments, concatenates them, and handles audio.

## Requirements

- Bash
- FFmpeg
- FFprobe
- awk
- Standard Unix utilities: `sort`, `sed`, `paste`, `head`, `date`, `mkdir`, `mv`, `ln`, `cp`, and `rm`.

### Encoder

H.264 by default, `h264_videotoolbox` when applicable. 
H.264 input retains its detected profile where supported. Output pixel formats and color metadata are selected according to the source.

## Usage

```bash
./r3.sh input-video [options]
```

### Options

| Option    | Description                                                                           |
| --------- | ------------------------------------------------------------------------------------- |
| `fs`      | Frame skip mode. Moves frames instead of preserving the original frame count.         |
| `mb`      | Enable motion blur with 3 frames.                                                     |
| `mb=N`    | Set motion blur frame count (2–16).                                                   |
| `mbj`     | Carry motion blur history across segment boundaries. Requires blur of at least 2.     |
| `fps=N`   | Set the output frame rate.                                                            |
| `n=N`     | Set the frame-drag block.                                                             |
| `k=N`     | Set the frame-drag offset.                                                            |
| `an`      | Disable audio.                                                                        |
| `an=FILE` | External audio file.                                                                  |
| `dev`     | Preserve the process directory for development and inspection and set verbose naming. |


```bash
./r3.sh input.mp4 fs mb=5
./r3.sh input.mp4 mb=5 mbj
./r3.sh input.mp4 fs fps=30 n=6 k=5 dev
./r3.sh input.mp4 an
./r3.sh input.mp4 an=loop.mp3

```

## Execution

The procedure divides the source video into keyframe-based segments, extracts their frames, applies frame dragging, encodes each segment, concatenates the encoded segments, and optionally muxes audio.

### 1. Segmentation

The script identifies keyframe packets using FFprobe's packet `K` flag and their presentation timestamps (`pts_time`).

The first detected keyframe timestamp is discarded. The remaining timestamps are used to split the source video using FFmpeg's segment muxer and stream copy (`-c copy`).

This is not a weighted keyframe-selection process. Every detected keyframe packet is considered.

Each segment is subsequently processed independently.

### 2. Frame drag

The frame-drag operation reorders frames in blocks.

The default block size (`n`) and offset (`k`) are derived from the GOP:

```text
gop = derived from fps

n = (gop + 2) / 5
    with fallback to 5 if n < 2

k = (n * 2) / 5
    with minimum value 1
```

| GOP | n   | k   |
| :-- | :-- | :-- |
| 25  | 5   | 2   |
| 30  | 6   | 2   |
| 60  | 12  | 4   |

For rational FPS values, GOP is rounded to the nearest integer. For decimal FPS values, the integer portion is used.

The frame-drag operation repeats every `n` frames, using the frame at position `i-k` as the replacement for position `i`.

For `n=5` and `k=2`, the operation is:

```text
source:  1 2 3 4 5
encode:  5 2 3 4 3
```

The first frame is overwritten in the first position, while the frame at the offset position is duplicated.

The pattern restarts independently in every segment. An incomplete final block is left untouched.

#### Frame skip (`fs`)

While the initial application maintains the frame count for each segment by default, resulting in extravagate drag, a frame skip `fs` mode ensures a real-time drag with few frame count.

In `fs` mode, files are moved instead. This overwrites existing files and removes frames from subsequent blocks.

For `n=5` and `k=2`:

```text
source:  1 2 3 4 5
encode:  1 5 2 4 3
```

The initial frame is temporarily moved to `00000.png`, allowing the first block to be processed.

Subsequent blocks overwrite their first slot, losing one frame per complete block after the first.

block 1 `1 2 3 4 5` becomes `1 5 2 4 3`. 
block 2 `6 7 8 9 10` becomes `10 7 9 8`, with frame 6 lost and 4 frames left.

The remaining frames are renumbered into a continuous sequence (`redig`).

Consequently, `fs` mode reduces the frame count (~20% at n=5, source fps=30). The effect plays back faster resulting with a drift and recommend `an` or `an=FILE`. 

`00000.png` is temporary, and `-start_number 1` is used when reading the renumbered frames.

### 3. Motion blur (`mb=N`)

Motion blur is implemented using FFmpeg's `tmix` video filter.

```text
tmix=frames=N
```

Blur is disabled by default.

- `mb` enables 3-frame blending.
- `mb=N` explicitly selects the number of frames.
- Values 0 and 1 effectively disable blur.
- Values 2–16 enable blending.

Motion blur can smooth out the visual discontinuities introduced by frame drag, but it cannot make unrelated adjacent frames genuinely flow into one another.

#### Motion blur at segment joins (`mbj`)

Normally, `tmix` runs independently for each encoded segment. Its history therefore resets at every segment boundary.

This can produce a noticeably sharper first frame in each new segment.

When `mbj` is enabled alongside blur of at least 2 frames, the script carries the previous segment's final `blur - 1` reordered frames into the next segment as pre-roll.

The process is:

1. Retain the previous segment's final `blur - 1` reordered frames.
2. Prepend those frames to the next segment.
3. Apply `tmix` to the combined sequence.
4. Trim the pre-roll frames after filtering.
5. Encode the remaining frames.
6. Save the current segment's final frames for the following segment.

The intended filter structure is:

```text
[0:v][1:v]concat=n=2:v=1:a=0,
tmix=frames=N,
trim=start_frame=PRE_ROLL_COUNT,
setpts=PTS-STARTPTS
```

If the current segment contains `F` frames and the pre-roll contains `P` frames, filtering produces `F + P` frames. Removing the first `P` leaves exactly `F` frames.

The pre-roll is saved after encoding so that the current segment can still read the previous segment's pre-roll.

`mbj` is silently ignored when blur is inactive.

### 4. Frame rate (`fps`)

The `fps=N` option controls the frame rate used during encoding.

It does not perform frame-rate resampling.

Frames extracted from the source are read at the selected frame rate, meaning that changing FPS can alter the resulting video duration and audio synchronization.

When omitted, the script attempts to detect the source average frame rate, falling back to the real frame rate if necessary. If neither can be detected, it uses 25 FPS.

The selected FPS also determines the GOP used by the encoder and the default drag parameters.

### 5. Audio mux

Audio behavior depends on the selected option.

| Option                            | Behavior                                                |
| --------------------------------- | ------------------------------------------------------- |
| No audio option                   | Uses the first audio track from the source, if present. |
| `an`                              | Produces video only.                                    |
| `an=FILE`                         | Uses the first audio track from an external file.       |
| External audio shorter than video | Loops the audio and cuts it at the video duration.      |

#### Source audio

The script copies the original audio stream when its codec is:

- AAC
- MP3
- AC3
- EAC3
- ALAC

Other audio codecs are re-encoded to AAC at 192 kbps.

If the source has no audio stream, the output is silent and a warning is displayed.

#### External audio

`an=FILE` replaces the source audio.

The flag:
- Accepts absolute and relative paths.
- Resolves `~/` against the user's home directory.
- Checks that the file exists and contains an audio stream.
- Loops the audio to video duration.
- Encodes the audio as AAC at 192 kbps.
- Trims the audio to the resulting video duration.

#### Synchronization warnings

When using source audio, the script compares the source duration with the processed video duration.

If the difference exceeds 0.1 seconds, it displays a warning that the source audio may be out of sync.

This is particularly relevant when using `fs` or a custom `fps` value.

```
Warning: video is `N`s but source is `N`s (fs mode or custom fps=).
Source audio will be out of sync. Consider an or an=FILE.
```

## Output and process files

The output is written next to the input video.

### Output naming

The output filename follows this pattern:

```text
<name>_r3x[_fs][_bN]_f<fps>[_j][_nN][_kN].mp4
```

Components:

| Suffix  | Meaning                                       |
| ------- | --------------------------------------------- |
| `_r3x`  | Processed video                               |
| `_fs`   | Frame skip mode                               |
| `_mbN`  | Motion blur with N frames (only when N \>= 2) |
| `_j`    | Motion blur segment joining                   |
| `_fpsN` | Output frame rate                             |
| `_nN`   | Explicitly supplied block size                |
| `_kN`   | Explicitly supplied offset                    |

**Note:** Parameterized output naming is enabled only when the `dev` flag is supplied. Without `dev`, the output uses the standard name suffixed with `_r3x`.


```text
video_r3x_fps25.mp4
video_r3x_fs_mb5_fps25.mp4
video_r3x_mb5_j_f30.mp4
video_r3x_fps30_n6_k2.mp4
```

### Working directory

The script creates a temporary directory next to the source:

```text
r3x_<timestamp>/
├── seg/
├── enc/
├── pre/
├── fr/
├── times_raw
├── list.txt
└── video.mp4
```

- `seg/` contains the source video segments.
- `enc/` contains the encoded segments.
- `pre/` contains motion-blur pre-roll frames.
- `fr/` contains the currently extracted and reordered frames.
- `times_raw` contains an additional keyframe timestamp listing. It is currently generated but not used by the processing procedure.
- `list.txt` contains the encoded segment list.
- `video.mp4` is the concatenated video before audio muxing.

Normally, the process directory is removed when the script exits.

When `dev` is supplied:

- Cleanup is disabled and the process directory is preserved.
- The directory name includes the applicable blur, FPS, block-size and offset parameters.
- The output filename includes the applicable processing parameter suffixes.

Without `dev`, the process directory is removed on exit and parameterized naming is disabled.

## Validation and error handling

The script validates:

- Input video existence.
- Recognized command-line options.
- Motion blur values between 0 and 16.
- Valid FPS values greater than zero.
- Frame-drag parameters (`n >= 2` and `1 <= k < n`).
- External audio file existence.
- Presence of an audio stream in external audio files.

The script aborts if a segment fails during processing or if an FFmpeg operation fails.

An exit trap removes the temporary process directory unless `dev` is enabled.

## Culprits

Earlier attempts to match the source frame count resulted in duplicate frames and subsequently a three-frame shortfall in a 3065-frame source divided into 25 segments.

With duplicates:

```text
3065 + N - L = 3087
```

After deduplication:

```text
3065 - L = 3062
```

Therefore:

```text
L = 3
N = 25
```

**Potential explanation, not a confirmed root cause:**

Keyframe timestamps are based on presentation timestamps, whereas `-c copy` segmentation operates on compressed packets in decode order.

With B-frames, packets can be stored in an order that differs from their display order. Frames displayed before a keyframe can therefore be stored after it and end up in the next segment without all their required references.

The decoder may consequently drop some frames.

This could explain a small frame-count discrepancy across multiple segments, but it has not been conclusively established.

The `00000.png` file in `fs` mode is intentional. It is used as a temporary safeguard before renumbering.

Frame loss in `fs` mode is a separate, expected behavior.

## Procedure

1. Parse and validate command-line options, input video and external audio.
2. Probe source h246 codec, profile, pixel format, color information, bitrate and FPS.
3. Derive GOP, block size and offset.
4. Select the encoder, output pixel format and color filter.
5. Create the process directory and cleanup trap.
6. Identify keyframe packet timestamps and split the source with stream copy.
7. For each segment:
	   - Extract PNG frames using passthrough timing.
	   - Apply frame dragging using hard links or file moves.
	   - Renumber frames in `fs` mode.
	   - Prepend previous-segment frames when `mbj` is enabled.
	   - Apply motion blur and color conversion.
	   - Trim pre-roll frames.
	   - Encode the segment.
	   - Save the new pre-roll for the next segment.
8. Concatenate encoded segments using stream copy.
9. Compare source and output durations when using source audio.
10. Copy or re-encode source audio, loop external audio, or produce video only.
11. Write the final output beside the input and clean up unless `dev` is enabled.
