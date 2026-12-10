#!/usr/bin/env python3
"""Lay out Daymail’s three promotional stills using the native rendering fixtures."""

import argparse
import math
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter, ImageFont

SIZE = (1600, 1000)
FONTS = Path('/System/Library/Fonts/Supplemental')
PAPER = '#f8f5ed'
INK = '#242b29'
MUTED = '#505750'


def face(name, size, index=0):
    return ImageFont.truetype(str(FONTS / name), size, index=index)


def caption(draw, xy, text, color, size=21):
    """Set small, spaced feature labels."""
    x, y = xy
    font = face('Galvji.ttc', size, 1)
    for char in text:
        draw.text((x, y), char, font=font, fill=color, anchor='lt')
        x += draw.textlength(char, font=font) + 2.1


def background(label, headline, description, tint, accent):
    canvas = Image.new('RGB', SIZE, PAPER)
    draw = ImageDraw.Draw(canvas)
    # The envelope illustration sits behind the native views. Its fold lines
    # remain distinct from the borders of the real controls in front of it.
    folds = Image.new('RGB', SIZE, tint)
    folded = ImageDraw.Draw(folds)
    line = Image.blend(Image.new('RGB', (1, 1), tint), Image.new('RGB', (1, 1), accent), 0.21).getpixel((0, 0))
    for offset in (0, 12, 24):
        folded.line([(570, 405 + offset), (1192, 837 + offset), (1620, 475 + offset)], fill=line, width=2)
    for offset in (0, 13, 26, 39, 52):
        folded.line([(x, 137 + offset + 15 * math.sin(x / 32)) for x in range(1290, 1580)], fill=line, width=3)
    folded.line([(580, 997), (915, 647)], fill=line, width=2)
    folded.line([(1394, 669), (1580, 883)], fill=line, width=2)
    mask = Image.new('L', SIZE)
    ImageDraw.Draw(mask).rounded_rectangle((600, 48, 1552, 952), radius=42, fill=255)
    canvas.paste(folds, mask=mask)

    # A small envelope gives the wordmark a postal motif without implying an app icon.
    draw.rounded_rectangle((66, 73, 110, 106), radius=4, outline=INK, width=3)
    draw.line([(68, 77), (88, 92), (108, 77)], fill=INK, width=3)
    draw.text((125, 68), 'Daymail', font=face('Galvji.ttc', 46, 1), fill=INK, anchor='lt')
    caption(draw, (67, 270), label, accent, 20)
    y = 333
    for i, line in enumerate(headline):
        font = face('Iowan Old Style.ttc', 97 if len(line) > 10 else 104, 2 if i else 0)
        draw.text((61, y), line, font=font, fill=INK, anchor='lt', stroke_width=0)
        y += 110
    y += 29
    for line in description:
        draw.text((67, y), line, font=face('Galvji.ttc', 31), fill=MUTED, anchor='lt')
        y += 45
    draw.line((67, 879, 521, 879), fill='#c9c8bc', width=2)
    draw.text((67, 902), 'macOS', font=face('Galvji.ttc', 22, 1), fill=INK, anchor='lt')
    draw.text((521, 902), 'Fictional mail', font=face('Galvji.ttc', 22), fill=MUTED, anchor='rt')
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
    white = Image.new('RGBA', panel.size, 'white')
    white.alpha_composite(panel)
    alpha = Image.new('L', (width, height))
    ImageDraw.Draw(alpha).rounded_rectangle((0, 0, width - 1, height - 1), radius=17, fill=255)
    x, y = origin
    shadow = Image.new('L', SIZE)
    shadow.paste(alpha, (x, y + 15))
    shadow = shadow.filter(ImageFilter.GaussianBlur(24)).point(lambda p: p * 0.19)
    canvas.paste('#292522', mask=shadow)
    canvas.paste(white.convert('RGB'), origin, alpha)


def triage(screen):
    canvas = background('INBOX TRIAGE', ['Before', 'you click.'],
        ['See why a message looks', 'suspicious while you read it.'], '#f2b48e', '#733b24')
    native_panel(canvas, screen, (820, 540), (0, 0, 248, 385), (643, 130), 447)
    native_panel(canvas, screen, (820, 540), (251, 0, 820, 395), (774, 304), 740)
    return canvas


def conversation(screen):
    canvas = background('CONVERSATION MAP', ['Back in', 'the thread.'],
        ['Jump straight to a message', 'in a numbered map of sent', 'and received mail.'], '#b9cbb0', '#365e46')
    native_panel(canvas, screen, (720, 540), (0, 0, 541, 445), (646, 274), 701)
    native_panel(canvas, screen, (720, 540), (542, 0, 720, 485), (1192, 130), 290)
    return canvas


def reply(screen):
    canvas = background('REPLY ASSISTANT', ['A reply in', 'your words.'],
        ['Refine a suggestion beside', 'your draft. Insert the version', 'you want to send.'], '#b9c4e7', '#394f86')
    native_panel(canvas, screen, (960, 620), (0, 0, 536, 228), (646, 138), 730)
    native_panel(canvas, screen, (960, 620), (624, 65, 960, 403), (937, 318), 562)
    return canvas


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('fixtures', type=Path, help='Directory containing the three native ScreenTests PNGs')
    args = parser.parse_args()
    destination = Path(__file__).resolve().parents[2] / 'docs' / 'marketing'
    destination.mkdir(parents=True, exist_ok=True)
    for filename, render in [('Triage light', triage), ('Numbered conversation map', conversation),
                             ('Compose conversation light', reply)]:
        with Image.open(args.fixtures / (filename + '.png')) as screen:
            render(screen).save(destination / f'daymail-{render.__name__}.webp', lossless=True, method=6)


if __name__ == '__main__':
    main()
