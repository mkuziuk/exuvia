#!/bin/zsh
# FFmpeg's linked macOS distributor publishes static Intel builds. Verify
# the fixed archives before extracting either executable. For updates, check
# both detached signatures against the key at https://evermeet.cx/ffmpeg/.
set -euo pipefail
tools=$(mktemp -d "${RUNNER_TEMP:?}/exuvia-media.XXXXXXXX")
mkdir -p "$RUNNER_TEMP/exuvia-archives"
cd "$RUNNER_TEMP/exuvia-archives"
# Avoid concurrent requests after HTTP 429. Check both digests before
# extracting anything, even on a cache hit.
for archive in ffmpeg-9.1.zip ffprobe-9.1.zip; do
  [[ ! -f $archive ]] || continue
  curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --retry 4 --retry-delay 4 --max-time 45 --retry-max-time 65 \
    --output "$archive" "https://evermeet.cx/ffmpeg/$archive"
done
/usr/bin/shasum -a 256 -c - <<'SHA256'
9962f7b3c01af9ac89673c91df9ef998343a280ac0857c295e2d2a301820598a  ffmpeg-9.1.zip
fe81b028c213d6387a5c6b315692b3ceddcd31eb6dae55bbcae257a862573918  ffprobe-9.1.zip
SHA256
for tool in ffmpeg ffprobe; do
  /usr/bin/unzip -p "$tool-9.1.zip" "$tool" > "$tools/$tool"
  chmod 755 "$tools/$tool"
done
print -r -- "$tools" >> "${GITHUB_PATH:?}"
