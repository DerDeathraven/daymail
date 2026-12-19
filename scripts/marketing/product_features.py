#!/usr/bin/env python3
"""Render the free-standing Daymail product stories and their individual pieces."""

import argparse
from pathlib import Path

from cutouts import CORAL, MINT, OUTPUT, PROOFS, SCREENS, Composition, fixture


def triage(screens):
    inbox = fixture(screens, 'Triage dark', (820, 540))
    art = Composition('triage', (1218, 668))
    art.waves(840, 68, 232, -6)
    art.place('inbox', inbox, (0, 29, 249, 208), 70, 85, 363, angle=6)
    art.place('delivery', inbox, (251, 80, 575, 155), 436, 177, 667, angle=-3)
    art.place('warning', inbox, (275, 193, 796, 270), 125, 407, 1026, radius=8, accent=CORAL)
    art.place('verdict', inbox, (281, 198, 400, 226), 73, 371, 398, radius=10, accent=CORAL)
    art.rays(481, 383, 24, 31, CORAL)
    return art


def conversation(proofs):
    thread = fixture(proofs, 'Press proof complete sidebar dark', (940, 910))
    art = Composition('conversation', (846, 942))
    art.waves(592, 56, 184, -6)
    art.place('subject', thread, (5, 96, 264, 166), 61, 43, 455, angle=4)
    art.place('question', thread, (640, 0, 940, 173), 193, 182, 592)
    art.place('offer', thread, (640, 259, 940, 352), 169, 713, 574, angle=-2)
    art.place('promise', thread, (650, 173, 930, 258), 60, 510, 696, accent=MINT)
    art.rays(60, 491, 126, 28)
    return art


def contact(proofs):
    profile = fixture(proofs, 'Press proof expanded history dark', (330, 600))
    art = Composition('contact', (862, 878))
    art.waves(49, 635, 206, -12)
    art.place('iris', profile, (0, 0, 265, 87), 63, 58, 510, angle=5)
    art.place('earlier-mail', profile, (0, 220, 330, 397), 188, 463, 611, angle=-3)
    art.place('cover-choice', profile, (0, 99, 330, 213), 100, 224, 681, accent=MINT)
    art.rays(775, 214, 55, 30)
    return art


def reply(proofs):
    chat = fixture(proofs, 'Press proof reply revision dark', (960, 690))
    art = Composition('reply', (752, 910))
    art.waves(476, 148, 218, -8)
    art.place('suggestion', chat, (624, 111, 960, 306), 58, 65, 569, angle=4)
    art.place('revision', chat, (624, 349, 960, 477), 84, 548, 620, angle=-3)
    art.place('request', chat, (646, 315, 944, 344), 72, 428, 640, radius=10, accent=MINT)
    art.place('insert', chat, (640, 438, 760, 462), 59, 699, 331, radius=6, accent=MINT)
    art.rays(54, 694, 134, 29)
    return art


def notification(proofs):
    window = fixture(proofs, 'Press proof floating preview dark', (510, 328))
    art = Composition('notification', (1100, 744))
    art.waves(804, 524, 260, -11)
    art.place('window', window, (0, 0, 510, 328), 80, 102, 869, angle=3, radius=9)
    art.place('open-message', window, (355, 42, 492, 66), 646, 146, 389, radius=6, accent=MINT)
    art.rays(1024, 131, 53, 39)
    return art


def annoyance(screens):
    settings = fixture(screens, 'Annoyance List from a message dark', (470, 340))
    mail = fixture(screens, 'Held message dark', (540, 580))
    art = Composition('annoyance', (1234, 1068))
    art.waves(856, 125, 309, -9)
    art.place('rules', settings, (0, 0, 470, 157), 89, 90, 817, angle=4)
    art.place('domain', settings, (12, 225, 203, 281), 174, 373, 508)
    art.place('offers', mail, (0, 79, 315, 192), 428, 533, 716, angle=-4)
    art.place('held', mail, (10, 238, 224, 282), 147, 779, 747, accent=MINT)
    art.rays(139, 765, 135, 47)
    return art


def unsubscribe(screens):
    mail = fixture(screens, 'Newsletter unsubscribe dark', (540, 580))
    requests = fixture(screens, 'Unsubscribe requests dark', (470, 410))
    art = Composition('unsubscribe', (1060, 670))
    art.waves(59, 419, 230, -8)
    art.place('newsletter', mail, (0, 83, 295, 164), 78, 71, 622, angle=4)
    art.place('confirmation', requests, (0, 220, 311, 330), 316, 318, 677, angle=-3)
    art.place('button', mail, (24, 227, 135, 248), 223, 225, 399, radius=6, accent=MINT)
    art.rays(636, 245, 4, 37)
    return art


def main():
    stories = (triage, conversation, contact, reply, notification, annoyance, unsubscribe)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--proofs', type=Path, default=PROOFS)
    parser.add_argument('--screens', type=Path, default=SCREENS)
    parser.add_argument('--output', type=Path, default=OUTPUT)
    parser.add_argument('--only', nargs='+', choices=[render.__name__ for render in stories])
    args = parser.parse_args()
    for render in stories:
        if args.only and render.__name__ not in args.only:
            continue
        directory = args.screens if render in (triage, annoyance, unsubscribe) else args.proofs
        render(directory).save(args.output)


if __name__ == '__main__':
    main()
