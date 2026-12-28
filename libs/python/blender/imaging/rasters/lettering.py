"""Cartouches read clockwise from the top edge."""

from functools import cache
from itertools import accumulate, cycle, pairwise
from pathlib import Path
import subprocess

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
from uharfbuzz import Buffer, Face, Font, RasterDraw, shape

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Name, NonNegative, Positive, Unit

# --- [TYPES] ----------------------------------------------------------------------------


class Cartouches(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Repeat inscriptions in rounded frames using a font file or Fontconfig pattern.

    Distances are fractions of the shorter page side. Rule and lettering use frame height.
    Colors use the picture's three channels, including plate ink amounts.
    """

    font: Name
    text: tuple[Name, ...]
    margin: NonNegative
    height: Positive
    length: Positive
    gap: NonNegative
    rule: Unit
    lettering: Unit
    border: tuple[Unit, Unit, Unit]
    ground: tuple[Unit, Unit, Unit]
    ink: tuple[Unit, Unit, Unit]
    language: str = ""

    def inscribed(self, picture: NDArray[numpy.float16], /) -> Outcome[NDArray[numpy.float16]]:
        """Returns the picture with the band, or the font or inscription that could not be drawn."""
        unit = min(picture.shape[:2])
        margin, height, gap = (round(unit * value) for value in (self.margin, self.height, self.gap))
        ends = margin + height + gap
        if not self.text or height < 1 or unit - 2 * ends <= height:
            return Ok(picture)

        @cache
        def marked(line: str, width: int, /) -> NDArray[numpy.float32]:
            buffer = Buffer()
            buffer.add_str(line)
            buffer.language = self.language
            buffer.guess_segment_properties()
            shape(font, buffer)
            positions = buffer.glyph_positions
            pens = accumulate(positions[:-1], lambda pen, pos: (pen[0] + pos.x_advance, pen[1] + pos.y_advance), initial=(0, 0))
            glyphs = tuple((item.codepoint, x + pos.x_offset, y + pos.y_offset) for item, pos, (x, y) in zip(buffer.glyph_infos, positions, pens, strict=True))
            boxes = tuple((x + box.x_bearing, y + box.y_bearing, box.width, box.height) for glyph, x, y in glyphs if (box := font.get_glyph_extents(glyph)) is not None)
            left, right = min(x for x, _, _, _ in boxes), max(x + w for x, _, w, _ in boxes)
            bottom, top = min(y + h for _, y, _, h in boxes), max(y for _, y, _, _ in boxes)
            scale = min((width - height) / (right - left), self.lettering * height / (top - bottom))
            pen = RasterDraw()
            for glyph, x, y in glyphs:
                pen.transform = (scale, 0, 0, scale, scale * (x - left), scale * (y - bottom))
                pen.draw_glyph(font, glyph)
            image = pen.render()
            if image is None:
                raise ValueError(line)
            bounds = image.extents
            mask = numpy.frombuffer(image.buffer, numpy.uint8).reshape(bounds.height, bounds.stride)[::-1, : bounds.width]
            return mask[:height, :width].astype(numpy.float32) / numpy.iinfo(numpy.uint8).max

        try:
            path = Path(self.font)
            source = path if path.is_file() else Path(subprocess.check_output(("fc-match", "--format=%{file}", "--", self.font), text=True))
            font = Font(Face(source.read_bytes()))
            page = picture.copy()
            border, ground, ink = (numpy.asarray((*color, 1.0), dtype=numpy.float32) for color in (self.border, self.ground, self.ink))
            inscriptions = cycle(self.text)
            for turn in range(4):
                strip = numpy.rot90(page, turn)[margin : margin + height, ends:-ends]
                span = strip.shape[1] + gap
                count = max(1, min(span // (2 * height + gap), round(span / (unit * self.length + gap))))
                for start, end in pairwise(round(span * index / count) for index in range(count + 1)):
                    cell = strip[:, start : end - gap]
                    width = cell.shape[1]
                    y, x = numpy.ogrid[:height, :width]
                    radius = height / 2
                    inside = radius + 0.5 - numpy.hypot(y + 0.5 - radius, numpy.maximum(numpy.abs(x + 0.5 - width / 2) - (width - height) / 2, 0))
                    area, fill = (numpy.clip(inside - inset, 0, 1).astype(numpy.float32)[..., None] for inset in (0, self.rule * height))
                    cell[:] = cell * (1 - area) + border * (area - fill) + ground * fill
                    letters = marked(next(inscriptions), width)
                    rows, columns = letters.shape
                    a, b = (height - rows) // 2, (width - columns) // 2
                    box = cell[a : a + rows, b : b + columns]
                    box[:] = box + (ink - box) * letters[..., None]
            return Ok(page)
        except (OSError, subprocess.CalledProcessError, ValueError, RuntimeError, ZeroDivisionError) as error:
            return Error(Fault.of(Reason.FAILED, self.font, error))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Cartouches"]
