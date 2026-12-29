#!/bin/sh
# Run the Fridge plugin inside KOReader's desktop build, headless, at Paperwhite resolution.
# Usage: tests/run.sh [output dir]    Screenshots + result.txt land in the output dir.
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KO="${KO:?set KO to a KOReader desktop build, e.g. KO=~/koreader}"
OUT="${1:-$(mktemp -d /tmp/fridgetest.XXXX)}"
mkdir -p "$OUT"

# Fresh copies of the plugins into KOReader (the cached download is otherwise untouched).
for p in fridge.koplugin smoke.koplugin; do [ -d "$KO/plugins/$p" ] && mv "$KO/plugins/$p" "$OUT/.old-$p"; done
[ -d "$KO/plugins/fridgetest.koplugin" ] && mv "$KO/plugins/fridgetest.koplugin" "$OUT/.old-fridgetest"
cp -R "$ROOT/fridge.koplugin" "$KO/plugins/"
cp -R "$ROOT/tests/fridgetest.koplugin" "$KO/plugins/"

KH="$(mktemp -d /tmp/fridgehome.XXXX)"
mkdir -p "$KH/.config/koreader/settings"
echo 'return { ["color_rendering"] = false, ["plugins_disabled"] = { ["coverbrowser"] = true }, ["virtual_keyboard_enabled"] = true }' > "$KH/.config/koreader/settings.reader.lua"

cd "$KO"
HOME="$KH" KO_MULTIUSER=1 LC_ALL=C.UTF-8 TZ=Asia/Singapore \
SDL_VIDEODRIVER=dummy EMULATE_READER_W=1072 EMULATE_READER_H=1448 EMULATE_READER_DPI=300 \
FRIDGETEST="$OUT" FRIDGETEST_SPRITE="${FRIDGETEST_SPRITE:-$ROOT/tests/fixtures/sprite.png}" timeout 120 ./reader.lua "$KH" > "$OUT/log.txt" 2>&1 || true

grep -E "^FRIDGETEST" "$OUT/log.txt" | sed 's/^FRIDGETEST /  /' || true
grep -nE "ERROR|stack traceback|attempt to" "$OUT/log.txt" | head -20 || true
cat "$OUT/result.txt" 2>/dev/null | head -1 || echo "FAIL (no result; see $OUT/log.txt)"
echo "OUT=$OUT"
