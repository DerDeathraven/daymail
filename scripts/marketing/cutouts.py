"""Layer native Daymail controls over transparent space for the product page."""

import math
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFilter


ROOT = Path(__file__).resolve().parents[2]
SCREENS = ROOT / 'build/product-page-fixtures'
PROOFS = ROOT / 'build/product-page-context-fixtures'
OUTPUT = ROOT / 'docs/marketing/product-page'
MINT = '#78E4B7'
CORAL = '#FF8576'


def fixture(directory, name, size):
    with Image.open(directory / (name + '.png')) as image:
        density, extra = divmod(image.width, size[0])
        if density not in (1, 2) or extra or image.height != size[1] * density:
            raise ValueError(f'Unexpected dimensions for {name}: {image.size}')
        return image.convert('RGBA'), density


def save_pair(image, directory, name):
    directory.mkdir(parents=True, exist_ok=True)
    image.save(directory / (name + '.png'), optimize=True)
    image.save(directory / (name + '.webp'), lossless=True, method=6, exact=True)


def rounded(size, radius, inset=0):
    # Oversample the outline only. The native text stays at capture resolution.
    width, height = size
    mask = Image.new('L', (width * 3, height * 3))
    bounds = (3 * inset, 3 * inset, 3 * (width - inset) - 1, 3 * (height - inset) - 1)
    ImageDraw.Draw(mask).rounded_rectangle(bounds, radius=3 * (radius - inset), fill=255)
    return mask.resize(size, Image.Resampling.LANCZOS)


def panel(view, rect, radius, accent):
    image, density = view
    box = tuple(edge * density for edge in rect)
    if not (0 <= box[0] < box[2] <= image.width and 0 <= box[1] < box[3] <= image.height):
        raise ValueError(f'Crop {box} extends outside the {image.size} capture')
    fragment = image.crop(box)
    # Standalone SwiftUI views sometimes omit the window material under their labels.
    surface = Image.new('RGBA', fragment.size, '#1e1e1e')
    surface.alpha_composite(fragment)
    radius = min(round(radius * density), min(surface.size) // 2)
    edge = rounded(surface.size, radius)
    inner = rounded(surface.size, radius, density)
    rim = Image.new('RGBA', surface.size, accent or '#C0D6CF')
    rim.putalpha(ImageChops.subtract(edge, inner).point(lambda p: p * (0.90 if accent else 0.34)))
    surface.alpha_composite(rim)
    surface.putalpha(edge)
    return surface


class Composition:
    """The layout uses export pixels. Crop bounds use the fixture’s macOS points."""

    def __init__(self, name, size):
        self.name = name
        self.canvas = Image.new('RGBA', size)
        self.pieces = {}

    def waves(self, x, y, width, angle=0):
        # A cropped postal cancellation, carried over from the campaign artwork.
        height = round(width * .32)
        wave = Image.new('RGBA', (3 * width, 3 * height))
        draw = ImageDraw.Draw(wave)
        for i in range(4):
            points = []
            for step in range(3 * width):
                phase = step / (3 * width)
                mid = height * (0.20 + i * .2)
                offset = height * .155 * math.sin(phase * math.pi * 3 - .8)
                points.append((step, round(3 * (mid + offset))))
            draw.line(points, fill=(116, 218, 172, 125), width=round(width * .032))
        wave = wave.resize((width, height), Image.Resampling.LANCZOS)
        wave = wave.rotate(angle, resample=Image.Resampling.BICUBIC, expand=True)
        self.canvas.alpha_composite(wave, (x, y))

    def rays(self, x, y, direction, length, color=MINT):
        # The same three short rays as the rising sun in the Daymail mark.
        stamp = Image.new('RGBA', (length * 12, length * 12))
        draw = ImageDraw.Draw(stamp)
        center = length * 6
        for delta in (-36, 0, 36):
            angle = math.radians(direction + delta)
            outer = 1.7 if delta == 0 else 1.32
            points = [(center + 3 * length * d * math.cos(angle),
                       center - 3 * length * d * math.sin(angle)) for d in (.60, outer)]
            stroke = round(length * .51)
            draw.line(points, fill=color, width=stroke)
            for px, py in points:
                r = stroke / 2
                draw.ellipse((px - r, py - r, px + r, py + r), fill=color)
        stamp = stamp.resize((4 * length, 4 * length), Image.Resampling.LANCZOS)
        self.canvas.alpha_composite(stamp, (x - 2 * length, y - 2 * length))

    def place(self, label, view, rect, left, top, width, *, angle=0, radius=12, accent=None):
        piece = panel(view, rect, radius, accent)
        self.pieces[label] = piece
        height = round(piece.height * width / piece.width)
        art = piece.resize((width, height), Image.Resampling.LANCZOS)
        if angle:
            art = art.rotate(angle, resample=Image.Resampling.BICUBIC, expand=True)
            left -= (art.width - width) // 2
            top -= (art.height - height) // 2
        if left < 0 or top < 0 or left + art.width > self.canvas.width or top + art.height > self.canvas.height:
            raise ValueError(f'The {self.name} {label} fragment extends outside the stage')

        blur = round(self.canvas.width * (.018 if accent else .014))
        shadow = Image.new('L', self.canvas.size)
        shadow.paste(art.getchannel('A'), (left, top + blur))
        shadow = shadow.filter(ImageFilter.GaussianBlur(blur))
        shade = Image.new('RGBA', self.canvas.size, '#030C0A')
        shade.putalpha(shadow.point(lambda p: max(0, p - 5) * .5))
        self.canvas.alpha_composite(shade)
        self.canvas.alpha_composite(art, (left, top))

    def save(self, output):
        save_pair(self.canvas, output, f'daymail-{self.name}')
        for label, image in self.pieces.items():
            save_pair(image, output / 'pieces', f'{self.name}-{label}')
        print(f'{self.name} {self.canvas.width} × {self.canvas.height} with {len(self.pieces)} cutouts')
