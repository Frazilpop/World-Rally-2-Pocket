#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# World Rally 2 (Pocket): the save states' proofs, in simulation. From the
# repository root, with the harness built on the Pocket's frame
# (PIX=jlrh OBJ=build/obj_st sim/wrally2/build.sh: the let-go waits for the
# raster's clock of the freeze, which the MAME frame's divider never brings
# round) and the ROM images in build/pocket:
#
#   tools/pocket/state_test.sh set <set> [first every last [frames]]
#       One run plays the race's inputs and never saves. Another, on the same
#       inputs, saves from frame <first> (400) at every <every> (90) up to
#       <last> (1800): its pictures, samples and 68000 accesses must be the
#       first's. Then every file is loaded into a board that has only run its
#       start-up, read back (the same file), let go, and held to the run that
#       never saved for <frames> (300). The board clocks lost must be the
#       first's too, frame for frame, and each save must freeze within LATE=
#       frames (1) of the one it was asked in (a wait loop can hold no clean
#       point: then it comes with the next IRQ 6; the power-on test holds
#       none for longer, and the board gives up at 120). SPREAD=<lines> asks each time that many lines further
#       round the frame (they come with IRQ 6 otherwise). <every> is 3 or more: the
#       pictures are numbered by the whole ones between saves.
#   tools/pocket/state_test.sh refuse <set> <another set>
#       Files of the other set (through the board's window and through the
#       bridge), of this one with another ROM sum, size or version, and of
#       zeros: each refused, the game's pictures, samples and
#       accesses those of a run that was sent nothing.
#   tools/pocket/state_test.sh pocket <set> <frame>
#       A saving run and one loaded from its file, the same to the clock, the
#       sound too. Then through pocket_state.sv with the bridge's clock: the
#       same file as the board's own window gives, and loads with and without
#       the Pocket's reset over them (a wake) and with the bridge slower,
#       each held to the run that never saved.
#
# Frames count IRQ 6. INPUTS= the input plan (build/sim/race.txt: the coin
# at 600, the race from about 1400), OUT= where the runs go
# (build/sim/states), EXTRA= more of the harness's options for every run
# ("--dsw dcff" is Test Mode), OBJ= the harness (build/obj_st), JOBS= runs at a time (2).
set -uo pipefail
cd "$(dirname "$0")/../.."
BIN="${OBJ:-build/obj_st}/tb_wrally2"; OUT="${OUT:-build/sim/states}"
INPUTS="${INPUTS:-build/sim/race.txt}"; JOBS="${JOBS:-2}"
SETS=(wrally2 wrally2a wrally2b wrally2c wrally2d)
CMP="python3 -I tools/pocket/state_compare.py"
fails=0
game() { local i; for i in "${!SETS[@]}"; do [ "${SETS[$i]}" = "$1" ] && echo "$i" && return; done; echo "no set $1" >&2; exit 2; }
run() { # dir set frames [args]: one run, its log in dir/log
    local d=$1 s=$2 n=$3; shift 3; mkdir -p "$d"
    "$BIN" "build/pocket/$s.rom" "$n" "$d" --game "$(game "$s")" --crc --inputs "$INPUTS" ${EXTRA:-} "$@" 2>&1 |
        grep -v '^frame ' > "$d/log"
}
slot() { while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do sleep 0.5; done; }
ok()  { if [ "$1" = 0 ]; then echo "PASS  $2"; else echo "FAIL  $2"; fails=$((fails + 1)); fi; }
same() { # what, reference, run, [args]
    local w=$1 t rc; shift
    t=$($CMP "$@"); rc=$?; ok $rc "$w: $(echo "$t" | grep -v -E '^(PASS|FAIL)$' | paste -sd';' -)"
}
# the file apart from its count of frames (bytes 0x1C to 0x1F)
samefile() { cmp -s <(head -c 28 "$1") <(head -c 28 "$2") && cmp -s <(tail -c +33 "$1") <(tail -c +33 "$2"); }
# after.txt of two runs, every line
sameafter() { [ -s "$1/after.txt" ] && cmp -s "$1/after.txt" "$2/after.txt"; }

[ -x "$BIN" ] || { echo "state_test.sh: need $BIN" >&2; exit 1; }
cmd=${1:-}; shift || true
case "$cmd" in
set)
    s=$1; first=${2:-400}; every=${3:-90}; last=${4:-1800}; n=${5:-300}
    [ "$every" -ge 3 ] || { echo "state_test.sh: every 3 frames or more" >&2; exit 2; }
    d=$OUT/$s; rm -rf "$d"; mkdir -p "$d"
    run "$d/ref" "$s" $((last + n + 20)) & slot
    run "$d/sav" "$s" $((last + 5)) --state-save "$first" "$PWD/$d/s" --save-every "$every" ${SPREAD:+--save-spread "$SPREAD"} &
    wait
    files=("$d"/s_*.sta); i=0
    # (each save leaves out the one picture its freeze touched)
    same "$s saving against never saving" "$d/ref" "$d/sav" --whole --min $((last - 5 - ${#files[@]}))
    t=$(awk -F, 'FNR == 1 { next } FNR == NR { r[$1] = $11; next }
        { n++; a += r[$1]; b += $11; if (r[$1] != $11) { d++; if (d == 1) f = $1 } }
        END { printf "%d frames, %d lost never saving, %d saving", n, a, b; if (d) printf ", %d frames differ, the first %d", d, f; exit !(n && !d) }' \
        "$d/ref/stats.csv" "$d/sav/stats.csv"); ok $? "$s board clocks lost: $t"
    t=$(sed -n 's/.*asked in \([0-9]*\) at line \([0-9]*\), at \([0-9]*\) \([0-9]*\) clocks on.*/\1 \2 \3 \4/p' "$d/sav/log" |
        awk -v late="${LATE:-1}" '{ n++; w = $3 - $1; if (w > 0) l++; if (w > w1) w1 = w; if (w > late) v++; if ($4 > m) { m = $4; q = $2 } }
        END { printf "%d saves, %d after its frame, the longest %d frames on, %d clocks to the freeze at most (asked at line %d)", n, l, w1, m, q; exit !(n && !v) }')
    ok $? "$s each save froze within ${LATE:-1} of its frame: $t"
    for f in "${files[@]}"; do
        slot; b=$(basename "$f" .sta)
        run "$d/$b" "$s" 100000 --state-load "$PWD/$f" --load-at 4 --resave "$PWD/$d/$b.again" --after "$n" &
        i=$((i + 1)); echo "$i of ${#files[@]}"
    done
    wait
    for f in "${files[@]}"; do
        b=$(basename "$f" .sta)
        samefile "$f" "$d/$b.again"; ok $? "$s $b read back"
        same "$s $b loaded against never saving" "$d/ref" "$d/$b" --min $((n - 5))
        grep -h "froze in" "$d/sav/log" | grep "/$b.sta" | sed 's/.*froze/      froze/'
    done ;;
refuse)
    s=$1; o=$2; d=$OUT/refuse-$s; rm -rf "$d"; mkdir -p "$d"
    run "$d/ref" "$s" 130 & slot
    run "$d/mine" "$s" 100000 --state-save 60 "$PWD/$d/mine.sta" --after 2 & slot
    run "$d/other" "$o" 100000 --state-save 60 "$PWD/$d/other.sta" --after 2 & wait
    python3 -I - "$d" <<'P'
import sys
d = sys.argv[1]; b = bytearray(open(d + "/mine.sta", "rb").read())
def out(n, at, v):
    c = bytearray(b); c[at] ^= v; open(f"{d}/{n}.sta", "wb").write(c)
# the header: magic 0-3, version 4-5, set 6-7, size 8-11, ROM words 12-15, sum 16-19
out("magic", 0, 1); out("version", 5, 1); out("set", 7, 2); out("size", 9, 1); out("words", 15, 1); out("sum", 18, 1)
open(d + "/zeros.sta", "wb").write(bytes(len(b)))
P
    for k in other magic version set size words sum zeros; do
        slot; run "$d/r_$k" "$s" 130 --state-load "$PWD/$d/$k.sta" --load-at 40 --after 100 &
    done
    slot; run "$d/r_bridge" "$s" 130 --state-load "$PWD/$d/other.sta" --load-at 40 --after 100 --pocket & wait
    for k in other magic version set size words sum zeros bridge; do
        grep -q "refused\|answered an error" "$d/r_$k/log"; ok $? "a file of wrong $k: refused"
        same "a file of wrong $k: the game" "$d/ref" "$d/r_$k" --whole --min 100
    done ;;
pocket)
    s=$1; f=$2; n=120; d=$OUT/pocket-$s; rm -rf "$d"; mkdir -p "$d"
    run "$d/ref" "$s" $((f + n + 20)) & slot
    run "$d/win" "$s" 100000 --state-save "$f" "$PWD/$d/win.sta" --after "$n" & slot
    run "$d/br" "$s" 100000 --state-save "$f" "$PWD/$d/br.sta" --after "$n" --pocket & wait
    samefile "$d/win.sta" "$d/br.sta"; ok $? "the bridge's file is the window's"
    same "saving through the bridge" "$d/ref" "$d/br" --whole --min $((f - 5))
    run "$d/lwin" "$s" 100000 --state-load "$PWD/$d/win.sta" --load-at 4 --after "$n" & slot
    L="--state-load $PWD/$d/br.sta --load-at 4 --pocket --after $n"
    run "$d/l" "$s" 100000 $L --resave "$PWD/$d/br.again" & slot
    run "$d/wake" "$s" 100000 $L --pocket-reset & slot
    run "$d/l150" "$s" 100000 $L --pocket-period 150 & wait
    sameafter "$d/win" "$d/lwin"; ok $? "saved beside loaded: every picture and every clock of sound"
    samefile "$d/br.sta" "$d/br.again"; ok $? "loaded through the bridge and read back"
    for k in lwin l wake l150; do same "loaded ($k) against never saving" "$d/ref" "$d/$k" --min $((n - 5)); done ;;
*)  sed -n '3,37p' "$0"; exit 2 ;;
esac
echo; [ $fails = 0 ] && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
