#!/bin/bash
# Makes RateProbe's test media: what BiliFast's AVPlayer gets from Bilibili, in shape. One keyframe per 5 s
# (PlayerRegistry.swift's keyframeTolerance note), separate fMP4 video and audio behind byte-range HLS playlists
# with an audio rendition group (bili_core's PlaylistBuilder), and the same H.264 picture and sound in one muxed MP4.
#
#   tools/rate_probe/make_media.sh          # writes tools/rate_probe/RateProbe/Media (gitignored), about 65 MB
set -euo pipefail
cd "$(dirname "$0")"
out=RateProbe/Media
seconds=90
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
rm -rf "$out"
mkdir -p "$out"

# testsrc draws a running clock, so a held picture shows; the sine beeps once a second, so a held sound shows.
source_mp4() { # name, video codec arguments...
  local name=$1
  shift
  ffmpeg -hide_banner -loglevel error -y \
    -f lavfi -i "testsrc=size=1920x1080:rate=30:duration=$seconds" \
    -f lavfi -i "sine=frequency=440:beep_factor=4:sample_rate=48000:duration=$seconds" \
    -map 0:v -map 1:a "$@" -pix_fmt yuv420p \
    -c:a aac -b:a 192k -ac 2 -movflags +faststart "$tmp/$name.mp4"
}

hls() { # name [video codecs string, for when ffmpeg writes none]
  local dir="$out/$1"
  mkdir -p "$dir"
  ffmpeg -hide_banner -loglevel error -y -i "$tmp/$1.mp4" -map 0:v -map 0:a -c copy \
    -f hls -hls_time 5 -hls_playlist_type vod -hls_segment_type fmp4 \
    -hls_flags single_file+independent_segments -master_pl_name master.m3u8 \
    -var_stream_map "v:0,agroup:aud,name:video a:0,agroup:aud,name:audio,default:yes" "$dir/%v.m3u8"
  # PlaylistBuilder always names the codecs; ffmpeg leaves HEVC's out.
  if [ -n "${2:-}" ] && ! grep -q 'CODECS=' "$dir/master.m3u8"; then
    sed -i '' -E "s/(RESOLUTION=[0-9x]+)/\1,CODECS=\"$2,mp4a.40.2\"/" "$dir/master.m3u8"
  fi
  # The same video with no audio rendition: whether the hitch needs the audio path at all.
  grep -v '^#EXT-X-MEDIA:TYPE=AUDIO' "$dir/master.m3u8" \
    | sed -E 's/,mp4a\.[0-9.]+//; s/,AUDIO="[^"]*"//' > "$dir/master_vonly.m3u8"
}

source_mp4 h264 -c:v libx264 -preset veryfast -profile:v high -tag:v avc1 \
  -g 150 -keyint_min 150 -sc_threshold 0 -b:v 3M -maxrate 4M -bufsize 6M
source_mp4 hevc -c:v libx265 -preset superfast -tag:v hvc1 \
  -x265-params "keyint=150:min-keyint=150:scenecut=0:log-level=error" -b:v 2M
# The same picture with its AAC at 44.1 kHz: an AAC frame is then 23.2 ms rather than 21.3 ms, which a 48 kHz
# output's IO buffer also is.
ffmpeg -hide_banner -loglevel error -y -i "$tmp/h264.mp4" \
  -f lavfi -i "sine=frequency=440:beep_factor=4:sample_rate=44100:duration=$seconds" \
  -map 0:v -map 1:a -c:v copy -c:a aac -b:a 192k -ac 2 -movflags +faststart "$tmp/h264-44k.mp4"
hls h264
hls hevc hvc1.1.6.L120.90
hls h264-44k
cp "$tmp/h264.mp4" "$out/h264/muxed.mp4"

# Where the keyframes really are, for the probe's GOP positions (they differ by codec and by container).
keyframes() { # file
  ffprobe -v error -select_streams v -skip_frame nokey -show_entries frame=pts_time -of csv=p=0 "$1" | sort -n
}
for name in h264 hevc h264-44k; do
  keyframes "$out/$name/video.m4s" > "$out/$name/keyframes_hls.txt"
done
keyframes "$out/h264/muxed.mp4" > "$out/h264/keyframes_mp4.txt"

du -sh "$out"
for dir in "$out"/*/; do
  echo "$dir: $(grep -h '^#EXT-X-STREAM-INF' "$dir/master.m3u8")"
done
