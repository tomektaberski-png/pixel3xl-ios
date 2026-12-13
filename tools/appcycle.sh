#!/bin/bash
# appcycle.sh - the app open/close benchmark: taps Notes and Settings on the home screen
# and swipes home, CYCLES times, while recording eagl's frame timeline (usb-live) and,
# with SAMPLE=NAME, sampling that process (bluesample). Short taps and swipes only: no
# long presses (they start icon editing). Icon positions: the current home screen.
#
#   tools/appcycle.sh OUTDIR [CYCLES]      -> OUTDIR/live.txt, OUTDIR/sample.txt, summary
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=$1; N=${2:-3}
mkdir -p "$OUT"
# one step per bluesh call: kern.bluetouch takes a short script only. APPS: the two icons'
# centres in screen pixels (default Notes, and Settings where it is now: row 4, column 3)
read -r A B <<< "${APPS:-180,710 898,1480}"
home="swipe,720,2940,720,1700,250"
steps=("tap,$A" "$home" "tap,$B" "$home")
secs=$((N * 4 * 5 + 6))   # 4 steps of 3 s each plus ~2 s a bluesh call
python3 tools/usb-live.py "$OUT/live.txt" --secs "$secs" >/dev/null 2>&1 &
live=$!
if [ -n "${SAMPLE:-}" ]; then
	python3 tools/bluesh.py run -t $((secs + 30)) /usr/local/bin/bluesample "$SAMPLE" "$((secs - 2))" "${SAMPLE_MS:-2}" > "$OUT/sample.txt" 2>&1 &
	samp=$!
fi
sleep 1
for ((i = 0; i < N; i++)); do
	for st in "${steps[@]}"; do
		python3 tools/bluesh.py touch "$st" >/dev/null
		sleep 3
	done
done
wait $live
[ -n "${SAMPLE:-}" ] && wait $samp
echo "$(grep -c "SWEET HID: touch 0 down" "$OUT/live.txt") of $((N * 4)) touches recorded"
python3 tools/jank.py "$OUT/live.txt"
