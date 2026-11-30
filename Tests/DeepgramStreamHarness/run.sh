#!/bin/zsh -f
# ./Tests/DeepgramStreamHarness/run.sh <audio.m4a> <normal|drop|offline> [offset_sec] [len_sec] [speed]
set -e
cd "$(dirname "$0")/../.."
OUT="/tmp/solar-copilot-deepgram-harness"
swiftc -parse-as-library \
  Sources/SolarCopilot/TranscriptionProvider.swift \
  Sources/SolarCopilot/DeepgramClient.swift \
  Sources/SolarCopilot/DeepgramLiveSession.swift \
  Sources/SolarCopilot/OggOpusEncoder.swift \
  Tests/DeepgramStreamHarness/main.swift -o "$OUT"
PCM="/tmp/solar-copilot-deepgram-harness-$$.pcm"
/opt/homebrew/bin/ffmpeg -v error -y -ss "${3:-0}" -t "${4:-180}" -i "$1" -ac 1 -ar 16000 -f s16le "$PCM"
"$OUT" "$PCM" "$2" "${5:-2}"; rc=$?
rm -f "$PCM"; exit $rc
