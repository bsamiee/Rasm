"""Bands of writing from the outlines of a shaped line. The four edges of a sheet read clockwise."""

from functools import cache
from itertools import accumulate, cycle, islice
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
    """Inscriptions repeated along the four sides of a picture, each in a rounded frame.

    Give a font file or a Fontconfig pattern and the writing in reading order. The margin, height,
    preferred length and gap are shares of the shorter side of the picture. The ruling and the
    height of the lettering are shares of the height of the frame. Colors are three channel values
    in the space of the associated RGBA picture, including ink amounts for a set of plates.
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
        try:
            file = Path(self.font)
            source = file if file.is_file() else Path(subprocess.check_output(("fc-match", "--format=%{file}", "--", self.font), text=True))
            face = Face(source.read_bytes())
            page = picture.copy()
            border, ground, ink = (numpy.asarray((*color, 1.0), dtype=numpy.float32) for color in (self.border, self.ground, self.ink))

            @cache
            def marked(line: str, width: int, /) -> NDArray[numpy.float32]:
                font, buffer = Font(face), Buffer()
                buffer.add_str(line)
                buffer.guess_segment_properties()
                buffer.language = self.language or buffer.language
                shape(font, buffer)
                positions = buffer.glyph_positions
                at = islice(accumulate((position.x_advance for position in positions), initial=0), len(positions))
                glyphs = tuple((item.codepoint, x + position.x_offset, position.y_offset) for item, position, x in zip(buffer.glyph_infos, positions, at, strict=True))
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
                return mask.astype(numpy.float32) / numpy.iinfo(numpy.uint8).max

            inscriptions = cycle(self.text)
            for turn in range(4):
                strip = numpy.rot90(page, turn)[margin : margin + height, ends:-ends]
                span = strip.shape[1] + gap
                count = max(1, min(span // (2 * height + gap), round(span / (unit * self.length + gap))))
                for number in range(count):
                    cell = strip[:, round(span * number / count) : round(span * (number + 1) / count) - gap]
                    width = cell.shape[1]
                    y, x = numpy.ogrid[:height, :width]
                    inside = height / 2 - numpy.hypot(y + 0.5 - height / 2, numpy.maximum(numpy.abs(x + 0.5 - width / 2) - (width - height) / 2, 0))
                    area = numpy.clip(inside + 0.5, 0, 1).astype(numpy.float32)[..., None]
                    fill = numpy.clip(inside + 0.5 - self.rule * height, 0, 1).astype(numpy.float32)[..., None]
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
