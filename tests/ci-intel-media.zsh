#!/bin/zsh
# FFmpeg's linked macOS distributor publishes static Intel builds. Verify
# the fixed archives before extracting either executable. For updates, check
# both detached signatures against the key at https://evermeet.cx/ffmpeg/.
set -euo pipefail
tools=$(mktemp -d "${RUNNER_TEMP:?}/exuvia-media.XXXXXXXX")
cd "$tools"
curl --parallel --fail-early --fail --silent --show-error --location \
  --proto '=https' --proto-redir '=https' --retry 2 --max-time 60 --retry-max-time 75 \
  --remote-name-all 'https://evermeet.cx/ffmpeg/{ffmpeg,ffprobe}-9.1.zip'
/usr/bin/shasum -a 256 -c - <<'SHA256'
9962f7b3c01af9ac89673c91df9ef998343a280ac0857c295e2d2a301820598a  ffmpeg-9.1.zip
fe81b028c213d6387a5c6b315692b3ceddcd31eb6dae55bbcae257a862573918  ffprobe-9.1.zip
SHA256
for tool in ffmpeg ffprobe; do
  /usr/bin/unzip -p "$tool-9.1.zip" "$tool" > "$tool"
  chmod 755 "$tool"
done
print -r -- "$tools" >> "${GITHUB_PATH:?}"
