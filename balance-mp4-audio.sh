#!/usr/bin/env bash

set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  balance-mp4-audio.sh INPUT.mp4 [OUTPUT.mp4]

Balances a stereo spoken-word MP4 by:
  1. Measuring the average level of each source channel.
  2. Compensating for the measured left/right difference.
  3. Mixing both channels to the center so playback is identical on both sides.
  4. Normalizing to -18 LUFS with a -2 dB true-peak ceiling.
  5. Copying the original H.264/video stream without re-encoding it.
  6. Verifying channel balance, duration, and stream hashes.

If OUTPUT.mp4 is omitted, the result is written beside the input as:
  INPUT - balanced audio.mp4

The script never overwrites an existing output file.

Environment overrides:
  FFMPEG_BIN   ffmpeg executable (default: ffmpeg)
  FFPROBE_BIN  ffprobe executable (default: ffprobe)
EOF
}

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

is_number() {
  [[ $1 =~ ^-?[0-9]+([.][0-9]+)?$ ]]
}

measure_channel() {
  local media_file=$1
  local channel=$2
  local report mean peak

  report=$("$ffmpeg_bin" -hide_banner -nostats -i "$media_file" -vn \
    -af "pan=mono|c0=c${channel},volumedetect" -f null - 2>&1)

  mean=$(printf '%s\n' "$report" | awk '/mean_volume:/ { value=$(NF-1) } END { print value }')
  peak=$(printf '%s\n' "$report" | awk '/max_volume:/  { value=$(NF-1) } END { print value }')

  [[ -n $mean && -n $peak ]] || die "Could not measure channel ${channel} in: $media_file"
  printf '%s %s\n' "$mean" "$peak"
}

stream_hash() {
  local media_file=$1
  local stream_selector=$2

  "$ffmpeg_bin" -v error -i "$media_file" -map "$stream_selector" \
    -c copy -f hash -hash sha256 - | awk -F= '/SHA256=/ { print $2 }'
}

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
  usage
  exit 0
fi

[[ $# -ge 1 && $# -le 2 ]] || {
  usage >&2
  exit 2
}

ffmpeg_bin=${FFMPEG_BIN:-ffmpeg}
ffprobe_bin=${FFPROBE_BIN:-ffprobe}

command -v "$ffmpeg_bin" >/dev/null 2>&1 || die "ffmpeg was not found."
command -v "$ffprobe_bin" >/dev/null 2>&1 || die "ffprobe was not found."

input_arg=$1
[[ -f $input_arg ]] || die "Input file does not exist: $input_arg"

input_dir=$(cd "$(dirname -- "$input_arg")" && pwd -P)
input="$input_dir/$(basename -- "$input_arg")"
input_name=$(basename -- "$input")
input_stem=${input_name%.*}

if [[ $# -eq 2 ]]; then
  output_arg=$2
  output_parent=$(dirname -- "$output_arg")
  [[ -d $output_parent ]] || die "Output directory does not exist: $output_parent"
  output_dir=$(cd "$output_parent" && pwd -P)
  output="$output_dir/$(basename -- "$output_arg")"
else
  output="$input_dir/$input_stem - balanced audio.mp4"
fi

[[ $input != "$output" ]] || die "Input and output paths must be different."
[[ ! -e $output ]] || die "Output already exists: $output"

audio_channels=$("$ffprobe_bin" -v error -select_streams a:0 \
  -show_entries stream=channels -of csv=p=0 "$input" | tr -d '\r')
[[ $audio_channels == 2 ]] || die "The first audio stream must be stereo; found ${audio_channels:-none} channels."

video_codec=$("$ffprobe_bin" -v error -select_streams v:0 \
  -show_entries stream=codec_name -of csv=p=0 "$input" | tr -d '\r')
[[ -n $video_codec ]] || die "No video stream was found in: $input"

temp_dir=$(mktemp -d "${TMPDIR:-/tmp}/balance-mp4-audio.XXXXXX")
temp_audio="$temp_dir/balanced-audio.m4a"
partial_output="$output.part.$$.mp4"

cleanup() {
  [[ ! -e $temp_audio ]] || rm -f -- "$temp_audio"
  [[ ! -d $temp_dir ]] || rmdir -- "$temp_dir"
  [[ ! -e $partial_output ]] || rm -f -- "$partial_output"
}
trap cleanup EXIT INT TERM

printf 'Analyzing source channels...\n'
read -r left_mean left_peak < <(measure_channel "$input" 0)
read -r right_mean right_peak < <(measure_channel "$input" 1)

is_number "$left_mean" || die "Left channel is silent or could not be measured (${left_mean})."
is_number "$right_mean" || die "Right channel is silent or could not be measured (${right_mean})."

read -r left_weight right_weight source_gap < <(
  awk -v left="$left_mean" -v right="$right_mean" 'BEGIN {
    quiet = (left < right) ? left : right
    left_gain = exp(log(10) * (quiet - left) / 20)
    right_gain = exp(log(10) * (quiet - right) / 20)
    total = left_gain + right_gain
    gap = left - right
    if (gap < 0) gap = -gap
    printf "%.10f %.10f %.1f\n", left_gain / total, right_gain / total, gap
  }'
)

printf '  Left:  mean %s dB, peak %s dB\n' "$left_mean" "$left_peak"
printf '  Right: mean %s dB, peak %s dB\n' "$right_mean" "$right_peak"
printf '  Measured imbalance: %s dB\n' "$source_gap"
printf '  Mix weights: left %s, right %s\n' "$left_weight" "$right_weight"

audio_filter="[0:a:0]pan=mono|c0=${left_weight}*c0+${right_weight}*c1,loudnorm=I=-18:TP=-2:LRA=11,pan=stereo|c0=c0|c1=c0,aresample=48000[aout]"

printf 'Rendering and normalizing the corrected audio...\n'
"$ffmpeg_bin" -hide_banner -loglevel warning -y -i "$input" -vn \
  -filter_complex "$audio_filter" -map '[aout]' -c:a aac -b:a 192k "$temp_audio"

printf 'Checking the corrected audio...\n'
read -r final_left_mean final_left_peak < <(measure_channel "$temp_audio" 0)
read -r final_right_mean final_right_peak < <(measure_channel "$temp_audio" 1)

qa_result=$(awk \
  -v lm="$final_left_mean" -v rm="$final_right_mean" \
  -v lp="$final_left_peak" -v rp="$final_right_peak" 'BEGIN {
    difference = lm - rm
    if (difference < 0) difference = -difference
    if (difference > 0.1) exit 1
    if (lp >= 0 || rp >= 0) exit 2
    printf "%.1f", difference
  }') || die "Corrected audio failed balance or clipping QA."

printf '  Left:  mean %s dB, peak %s dB\n' "$final_left_mean" "$final_left_peak"
printf '  Right: mean %s dB, peak %s dB\n' "$final_right_mean" "$final_right_peak"
printf '  Remaining imbalance: %s dB\n' "$qa_result"

printf 'Copying the original video and attaching the corrected audio...\n'
"$ffmpeg_bin" -hide_banner -loglevel warning -y \
  -i "$input" -i "$temp_audio" \
  -map 0:v:0 -map 1:a:0 -map_metadata 0 -map_chapters 0 \
  -c copy -movflags +faststart "$partial_output"

input_duration=$("$ffprobe_bin" -v error -show_entries format=duration \
  -of default=noprint_wrappers=1:nokey=1 "$input")
output_duration=$("$ffprobe_bin" -v error -show_entries format=duration \
  -of default=noprint_wrappers=1:nokey=1 "$partial_output")

awk -v input="$input_duration" -v output="$output_duration" 'BEGIN {
  difference = input - output
  if (difference < 0) difference = -difference
  if (difference > 0.25) exit 1
}' || die "Output duration differs from the input by more than 0.25 seconds."

printf 'Verifying copied streams...\n'
input_video_hash=$(stream_hash "$input" 0:v:0)
output_video_hash=$(stream_hash "$partial_output" 0:v:0)
[[ -n $input_video_hash && $input_video_hash == "$output_video_hash" ]] || \
  die "The output video stream does not match the original."

temp_audio_hash=$(stream_hash "$temp_audio" 0:a:0)
output_audio_hash=$(stream_hash "$partial_output" 0:a:0)
[[ -n $temp_audio_hash && $temp_audio_hash == "$output_audio_hash" ]] || \
  die "The verified audio stream changed during muxing."

mv -- "$partial_output" "$output"

printf '\nDone.\n'
printf 'Output: %s\n' "$output"
printf 'Video: copied unchanged (%s)\n' "$video_codec"
printf 'Audio: AAC stereo, 48 kHz, 192 kb/s, centered and balanced\n'
