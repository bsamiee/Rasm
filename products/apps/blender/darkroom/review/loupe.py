"""Magnify the pixels under the cursor in an Image Editor."""

from enum import IntEnum
from functools import partial
from typing import Final

import gpu
import msgspec

from rasm.editors.drawing.canvas import Canvas, RoundedRect
from rasm.editors.drawing.geometry import Geometry
from rasm.editors.drawing.textures import TexelEncoding
from rasm.editors.rectangles import Rect
from rasm.editors.theme import CLEAR, display_color, Spacing

# --- [VALUES] ---------------------------------------------------------------------------

RETICLE: Final = Geometry.of("LINES", ((-1.0, 0.0), (-0.3, 0.0), (0.3, 0.0), (1.0, 0.0), (0.0, -1.0), (0.0, -0.3), (0.0, 0.3), (0.0, 1.0)), width=1.25)

# --- [TYPES] ----------------------------------------------------------------------------


class LoupeZoom(IntEnum):
    """Screen pixels per image pixel."""

    X1 = 1
    X2 = 2
    X4 = 4

    @property
    def caption(self) -> str:
        """Magnification as a ratio."""
        return f"{self.value}:1"


class LoupeState(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Full-resolution picture under the loupe with its magnification."""

    texture: gpu.types.GPUTexture
    encoding: TexelEncoding
    zoom: LoupeZoom

    def drawn(self, canvas: Canvas) -> None:
        """Magnifies the image pixels under the cursor."""
        side = min(canvas.metrics.unit * 8.0, 0.75 * min(canvas.extent.width, canvas.extent.height))
        for x, y in canvas.pointer.filter(lambda point: side > 4.0 and canvas.extent.contains(*point)).to_list():
            across, up = canvas.region.view2d.region_to_view(x, y)
            if 0.0 <= across < 1.0 and 0.0 <= up < 1.0:
                canvas.clipped(canvas.extent, partial(self.magnified, canvas, (x, y), (across, up), side))

    def magnified(self, canvas: Canvas, at: tuple[float, float], shares: tuple[float, float], side: float, /) -> None:
        """Draws the enlarged pixels around a share of the picture, a reticle on the one it falls in, and the magnification below."""
        (x, y), (across, up), metrics = at, shares, canvas.metrics
        frame, ink = Rect.centered(at, side, side), display_color(metrics.theme.user_interface.gizmo_primary)
        width, height, arm = self.texture.width * self.zoom, self.texture.height * self.zoom, float(metrics.scaled(10.0))
        self.texture.filter_mode(self.zoom < LoupeZoom.X1)
        canvas.checkered(frame)
        canvas.clipped(frame, partial(canvas.image, self.texture, Rect(x - across * width, y - up * height, width, height), encoding=self.encoding))
        canvas.boxes(RoundedRect(rect=frame, fill=CLEAR, edge=ink, edge_width=1.5))
        canvas.draw(RETICLE, within=Rect(x, y, arm, arm), color=ink)
        canvas.text(self.zoom.caption, (x, frame.y - metrics.spaced(Spacing.BOX)), color=ink, anchor=(0.5, 1.0))
