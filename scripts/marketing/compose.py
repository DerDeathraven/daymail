#!/usr/bin/env python3
"""Lay out Daymail’s promotional stills using the native rendering fixtures."""

import argparse
import math
from contextlib import ExitStack
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter, ImageFont

SIZE = (1600, 1000)
FONTS = Path('/System/Library/Fonts/Supplemental')
BACKGROUND = '#12141B'
PANEL = '#18221E'
HEADING = '#EDF7F2'
BODY = '#B4CABE'
ACCENT = '#65D8A5'


def face(name, size, index=0):
    return ImageFont.truetype(str(FONTS / name), size, index=index)


def caption(draw, xy, text, color, size=21):
    """Set small, spaced feature labels."""
    x, y = xy
    font = face('Galvji.ttc', size, 1)
    for char in text:
        draw.text((x, y), char, font=font, fill=color, anchor='lt')
        x += draw.textlength(char, font=font) + 2.1


def wordmark(draw, x, y):
    draw.rounded_rectangle((x, y, x + 44, y + 33), radius=4, outline=ACCENT, width=3)
    draw.line([(x + 2, y + 4), (x + 22, y + 19), (x + 42, y + 4)], fill=ACCENT, width=3)
    draw.text((x + 59, y - 5), 'Daymail', font=face('Galvji.ttc', 46, 1), fill=HEADING, anchor='lt')


def background(label, headline, description):
    canvas = Image.new('RGB', SIZE, BACKGROUND)
    draw = ImageDraw.Draw(canvas)
    # The envelope illustration sits behind the native views. Its fold lines
    # remain distinct from the borders of the real controls in front of it.
    folds = Image.new('RGB', SIZE, PANEL)
    folded = ImageDraw.Draw(folds)
    line_color = Image.blend(Image.new('RGB', (1, 1), PANEL), Image.new('RGB', (1, 1), ACCENT), 0.28).getpixel((0, 0))
    for offset in (0, 12, 24):
        folded.line([(570, 405 + offset), (1192, 837 + offset), (1620, 475 + offset)], fill=line_color, width=2)
    for offset in (0, 13, 26, 39, 52):
        folded.line([(x, 137 + offset + 15 * math.sin(x / 32)) for x in range(1290, 1580)], fill=line_color, width=3)
    folded.line([(580, 997), (915, 647)], fill=line_color, width=2)
    folded.line([(1394, 669), (1580, 883)], fill=line_color, width=2)
    mask = Image.new('L', SIZE)
    ImageDraw.Draw(mask).rounded_rectangle((600, 48, 1552, 952), radius=42, fill=255)
    canvas.paste(folds, mask=mask)

    # A small envelope gives the wordmark a postal motif without implying an app icon.
    wordmark(draw, 66, 73)
    caption(draw, (67, 270), label, ACCENT, 20)
    y = 333
    for i, line in enumerate(headline):
        font = face('Iowan Old Style.ttc', 97 if len(line) > 10 else 104, 2 if i else 0)
        draw.text((61, y), line, font=font, fill=HEADING, anchor='lt', stroke_width=0)
        y += 110
    y += 29
    for line in description:
        draw.text((67, y), line, font=face('Galvji.ttc', 31), fill=BODY, anchor='lt')
        y += 45
    draw.line((67, 879, 521, 879), fill=line_color, width=2)
    draw.text((67, 902), 'macOS', font=face('Galvji.ttc', 22, 1), fill=HEADING, anchor='lt')
    return canvas


def native_panel(canvas, screen, points, crop, origin, width):
    # Fixture coordinates are in macOS points. Keep Retina exports at their
    # original density until the final resize so the glyphs stay crisp.
    scale = screen.width / points[0]
    if abs(screen.height - points[1] * scale) > 2:
        raise ValueError(f'Unexpected aspect ratio for a {points} point fixture: {screen.size}')
    panel = screen.crop(tuple(round(v * scale) for v in crop)).convert('RGBA')
    height = round(width * panel.height / panel.width)
    panel = panel.resize((width, height), Image.Resampling.LANCZOS)
    # Isolated SwiftUI views can have transparent backgrounds. Use the same
    # dark surface as the native message reader beneath their text and controls.
    opaque = Image.new('RGBA', panel.size, '#1e1e1e')
    opaque.alpha_composite(panel)
    alpha = Image.new('L', (width, height))
    ImageDraw.Draw(alpha).rounded_rectangle((0, 0, width - 1, height - 1), radius=17, fill=255)
    x, y = origin
    shadow = Image.new('L', canvas.size)
    shadow.paste(alpha, (x, y + 15))
    shadow = shadow.filter(ImageFilter.GaussianBlur(24)).point(lambda p: p * 0.19)
    canvas.paste('#090D0B', mask=shadow)
    canvas.paste(opaque.convert('RGB'), origin, alpha)
    ImageDraw.Draw(canvas).rounded_rectangle((x, y, x + width - 1, y + height - 1),
                                             radius=17, outline='#425249', width=2)


def annoyance(editor, reader):
    canvas = background('ANNOYANCE LIST', ['A quieter', 'inbox.'],
        ['Hold mail from a sender', 'or company. Let important', 'messages through.'])
    native_panel(canvas, editor, (470, 340), (0, 0, 470, 283), (646, 128), 761)
    native_panel(canvas, reader, (540, 580), (7, 82, 535, 271), (822, 575), 680)
    return canvas


def unsubscribe(reader, requests):
    canvas = background('UNSUBSCRIBE', ['Leave the', 'list.'],
        ['Unsubscribe from a newsletter', 'as you read it. Track the', 'publisher’s response.'])
    native_panel(canvas, reader, (540, 580), (8, 82, 534, 227), (646, 165), 817)
    native_panel(canvas, reader, (540, 580), (16, 230, 415, 281), (675, 378), 834)
    native_panel(canvas, requests, (470, 410), (9, 222, 383, 328), (813, 546), 688)
    return canvas


def triage(screen):
    canvas = background('INBOX TRIAGE', ['Before', 'you click.'],
        ['See why a message looks', 'suspicious while you read it.'])
    native_panel(canvas, screen, (820, 540), (0, 0, 248, 385), (643, 130), 447)
    native_panel(canvas, screen, (820, 540), (251, 0, 820, 395), (774, 304), 740)
    return canvas


def conversation(screen):
    canvas = background('CONVERSATION SUMMARY', ['The thread,', 'in brief.'],
        ['See what’s settled for Friday’s', 'press run and what Iris still', 'needs before she books it.'])
    # Keep the actual reader and its sidebar together behind the enlarged recap.
    native_panel(canvas, screen, (900, 760), (0, 0, 900, 509), (632, 94), 874)
    native_panel(canvas, screen, (900, 760), (613, 0, 900, 110), (724, 606), 788)
    return canvas


def contact(profile, source):
    canvas = background('CONTACT HISTORY', ['What Iris', 'asked for.'],
        ['Iris chose the cover stock in', 'another thread. Reopen that', 'email from her contact history.'])
    native_panel(canvas, profile, (330, 600), (0, 0, 330, 303), (646, 88), 610)
    native_panel(canvas, source, (560, 390), (0, 57, 560, 270), (780, 658), 732)
    return canvas


def reply(screen):
    canvas = background('REPLY ASSISTANT', ['Reply with', 'the details.'],
        ['Draft a one-to-one reply using', 'Iris’s earlier notes on paper', 'stock and page count.'])
    native_panel(canvas, screen, (960, 540), (0, 0, 624, 177), (646, 118), 780)
    native_panel(canvas, screen, (960, 540), (624, 65, 960, 343), (782, 328), 730)
    return canvas


def sidebar(screen):
    # A short masthead gives the uninterrupted reader almost the entire poster width.
    canvas = Image.new('RGB', (1600, 1640), BACKGROUND)
    draw = ImageDraw.Draw(canvas)
    wordmark(draw, 52, 48)
    regular = face('Iowan Old Style.ttc', 67)
    italic = face('Iowan Old Style.ttc', 67, 2)
    right = 1548
    split = right - draw.textlength('sidebar.', font=italic)
    draw.text((split - draw.textlength('The reader ', font=regular), 66), 'The reader ',
              font=regular, fill=HEADING, anchor='lm')
    draw.text((split, 66), 'sidebar.', font=italic, fill=HEADING, anchor='lm')
    draw.rounded_rectangle((28, 124, 1572, 1619), radius=34, fill=PANEL)
    native_panel(canvas, screen, (940, 910), (0, 0, 940, 910), (48, 143), 1504)
    return canvas


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('fixtures', type=Path, help='Directory containing the native ScreenTests PNGs')
    images = [
        (annoyance, ['Annoyance List from a message dark', 'Held message dark']),
        (unsubscribe, ['Newsletter unsubscribe dark', 'Unsubscribe requests dark']),
        (triage, ['Triage dark']),
        (conversation, ['Press proof recap dark']),
        (contact, ['Press proof history dark', 'Press proof source dark']),
        (reply, ['Press proof reply dark']),
        (sidebar, ['Press proof complete sidebar dark']),
    ]
    parser.add_argument('--only', nargs='+', choices=[render.__name__ for render, _ in images],
                        help='Render selected posters from their fixtures')
    args = parser.parse_args()
    destination = Path(__file__).resolve().parents[2] / 'docs' / 'marketing'
    destination.mkdir(parents=True, exist_ok=True)
    for render, filenames in images:
        if args.only and render.__name__ not in args.only:
            continue
        with ExitStack() as stack:
            screens = [stack.enter_context(Image.open(args.fixtures / (name + '.png'))) for name in filenames]
            render(*screens).save(destination / f'daymail-{render.__name__}.webp', lossless=True, method=6)


if __name__ == '__main__':
    main()
