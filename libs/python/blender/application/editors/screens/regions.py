"""Tag redraw requests and convert region pixels to editor coordinates."""

from collections.abc import Iterable
from typing import TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, option
from expression.collections import seq

from rasm.datablocks.rna.paths import root_in
from rasm.editors.resources.theme import Metrics
from rasm.editors.screens.areas import areas, Located
from rasm.records.faults import Outcome

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


def redrawn() -> Outcome[Option[str]]:
    """Tags screen areas for redraw and leaves the undo history unchanged."""
    seq.iter(lambda where: where.area.tag_redraw())(where for manager in root_in(bpy.types.WindowManager, bpy.context).to_list() for where in areas(manager.windows))
    return Ok(NOTHING)


def tag_regions(targets: Iterable[Located], *, region_type: "Option[rna_enums.RegionTypeItems]" = NOTHING, refresh_popup: bool = False) -> None:
    """Tags only regions matching `targets` (and optional `region_type`) via `Region.tag_redraw()`, plus active popup via `tag_refresh_ui()` when requested."""
    seq.iter(lambda region: region.tag_redraw())(
        region for at in targets for region in at.region.map(lambda held: (held,)).default_with(lambda: at.area.regions) if region.type == region_type.default_value(region.type)
    )
    if refresh_popup:
        seq.iter(lambda popup: popup.tag_refresh_ui())(option.of_optional(bpy.context.region_popup).to_list())


def to_view(located: Located, x: float, y: float) -> Option[tuple[float, float]]:
    """Returns editor coordinates of located region pixels without NumPy wrapping, Nothing without a region."""

    def viewed(region: bpy.types.Region) -> tuple[float, float]:
        coords = region.view2d.region_to_view(x, y)
        scale = view_scale(located.area)
        return coords[0] / scale, coords[1] / scale

    return located.region.map(viewed)


def view_scale(area: bpy.types.Area) -> float:
    """Returns the editor to View2D scale, the interface scale in a node editor and 1 elsewhere."""
    return Metrics.read().scale if area.type == "NODE_EDITOR" else 1.0


__all__ = ["redrawn", "tag_regions", "to_view", "view_scale"]
