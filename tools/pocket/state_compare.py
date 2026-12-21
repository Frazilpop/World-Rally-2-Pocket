#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# World Rally 2 (Pocket): a run set beside the one it should be, from tb_wrally2
# --crc's two files: every picture, every sample, every 68000 access.
#
#   python3 -I tools/pocket/state_compare.py <reference dir> <run dir> [--clock] [--min N] [--whole]
#
# The run's lines are found in the reference by their numbers. A loaded run's
# first line of each file starts at its let-go, part way through a frame, so it
# is left out unless --whole says the two runs both start theirs there.
# --clock also compares the sound clock by clock: for a saving run against one
# loaded from its file, which go on in step to the clock. Against a run that
# never saved the same samples fall a few clocks elsewhere. --min N: at least N
# frames must have been there to compare.
import sys


def read(path):
    return [l.split() for l in open(path) if l.strip()]


def main():
    args = sys.argv[1:]
    clock, whole, least = "--clock" in args, "--whole" in args, 1
    if "--min" in args:
        i = args.index("--min")
        least = int(args[i + 1])
        del args[i:i + 2]
    dirs = [a for a in args if not a.startswith("--")]
    if len(dirs) != 2:
        sys.exit(__doc__ or "usage: state_compare.py <reference dir> <run dir>")
    bad = False
    for name, what in (("pics.txt", "pictures"), ("board.txt", "frames of samples and 68000 accesses")):
        ref = {l[0]: l[1:] for l in read(f"{dirs[0]}/{name}")}
        run = read(f"{dirs[1]}/{name}")[0 if whole else 1:]
        n = 0
        for l in run:
            want, got = ref.get(l[0]), l[1:]
            if want is None:
                continue
            if name == "pics.txt" and not clock:
                want, got = want[:1], got[:1]
            if want != got:
                print(f"{name}: the first to differ is {l[0]}, after {n} the same: {' '.join(want)} | {' '.join(got)}")
                bad = True
                break
            n += 1
        else:
            print(f"{n} {what} the same{', sound to the clock' if clock and name == 'pics.txt' else ''}")
            if n < least:
                print(f"{name}: too few to say (wanted {least})")
                bad = True
    print("FAIL" if bad else "PASS")
    sys.exit(bad)


main()
