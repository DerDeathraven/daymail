#!/usr/bin/env python3
"""Stage the selected inbox, open proof, thread recap and earlier cover decision."""

import argparse
from pathlib import Path

from cutouts import MINT, OUTPUT, SCREENS, Composition, fixture


SOURCE = SCREENS / 'Daymail product window composite dark.png'


def export(source, output):
    window = fixture(source.parent, source.stem, (1380, 802))
    art = Composition('workspace', (1428, 850))
    # Keep the top of the combined inbox level for the site's peeking envelope.
    art.waves(609, 158, 370, -8)
    art.place('inbox', window, (0, 0, 516, 275), 70, 32, 582)
    art.place('conversation', window, (1104, 52, 1380, 340), 888, 74, 442, angle=-4)
    art.place('message', window, (517, 142, 1103, 581), 223, 355, 564, angle=2)
    art.place('cover-choice', window, (1104, 464, 1380, 578), 796, 520, 510, accent=MINT)
    art.rays(1312, 738, -34, 36)
    art.save(output)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=SOURCE)
    parser.add_argument('--output', type=Path, default=OUTPUT)
    args = parser.parse_args()
    export(args.source, args.output)
