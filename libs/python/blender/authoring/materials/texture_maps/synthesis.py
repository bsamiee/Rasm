"""Make a material that repeats from pictures of one surface."""

from collections.abc import Generator
from functools import partial
from itertools import takewhile
from pathlib import Path
from typing import Annotated, Final

import bpy
from expression import option
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.operators.files import OpenFiles
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult, Report
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT
from rasm.datablocks.rna.values import length_scale
from rasm.materials.baking.surfaces import install_maps
from rasm.materials.designs.materials import active_item
from rasm.materials.designs.trees import NAMESPACE
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.names import words
from rasm.records.progress import chained, continued
from rasm.textures.materials.maps import MaterialMaps
from rasm.textures.materials.texture_sets import TextureSet
from rasm.textures.synthesis.exemplars import Exemplar
from rasm.textures.synthesis.solver import Synthesis

# --- [VALUES] ---------------------------------------------------------------------------

_IMAGE_EXTENSIONS: Final[tuple[str, ...]] = tuple(sorted(bpy.path.__dict__["extensions_image"]))

# --- [TYPES] ----------------------------------------------------------------------------


class RepeatingTile(bpy.types.PropertyGroup):
    """What the pictures show, and the tile made from them."""

    width: Annotated[
        float, bpy.props.FloatProperty(name="Picture Width", description="Length of the surface the pictures show from left to right", subtype="DISTANCE", min=0.0001, soft_max=10.0, default=1.0)
    ]
    size: Annotated[
        tuple[float, float],
        bpy.props.FloatVectorProperty(name="Tile Size", description="Width and height after which the material repeats", size=2, subtype="XYZ_LENGTH", min=0.0001, soft_max=20.0, default=(2.0, 2.0)),
    ]
    use_whole_repeats: Annotated[
        bool, bpy.props.BoolProperty(name="Whole Courses", description="Take the nearest size that holds whole bricks, tiles or threads, so none is cut where the material repeats", default=True)
    ]
    texels: Annotated[int, bpy.props.IntProperty(name="Texels", description="Texels on the longer side, fewer where the pictures hold less detail", min=64, soft_min=512, max=16384, default=4096)]
    evened: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Even Light Past",
            description="Take out changes in brightness wider than this, as light falling across a photograph. 0 keeps the brightness as it is",
            subtype="DISTANCE",
            min=0.0,
            default=0.0,
        ),
    ]
    effort: Annotated[float, bpy.props.FloatProperty(name="Effort", description="Times each patch is tried again in search of a better fit", min=0.0, soft_max=10.0, default=3.0)]
    seed: Annotated[int, bpy.props.IntProperty(name="Seed", description="Another number lays the patches another way", min=0)]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _tile_controls(layout: bpy.types.UILayout, _context: bpy.types.Context, form: RepeatingTile, _addon: Addon, /) -> None:
    layout.use_property_split = True
    seq.iter(partial(layout.prop, form))(("width", "size", "use_whole_repeats", "texels", "evened", "effort", "seed"))


def _exemplar(paths: tuple[Path, ...], width: float, evened: float, /) -> Outcome[tuple[Exemplar, tuple[Path, ...]]]:
    """Reads the pictures of a surface `width` meters across, with the files whose names tell no map."""

    def sized(textures: TextureSet, /) -> Outcome[tuple[Exemplar, tuple[Path, ...]]]:
        columns, rows = textures.native
        return msgspec.structs.replace(textures, size=(width, width * rows / columns)).maps().map(lambda maps: (Exemplar(maps=maps, evened=evened or None), textures.unmatched))

    return TextureSet.read(paths).bind(sized)


@Operator.of(RepeatingTile, condition=ACTIVE_OBJECT, invoke=OpenFiles[RepeatingTile](extensions=lambda _: _IMAGE_EXTENSIONS), draw=_tile_controls, icon="TEXTURE")
def make_repeating_material(call: Call[RepeatingTile]) -> Generator[float, None, Outcome[OperatorResult]]:
    """Makes a material that repeats without a seam from a photograph or a scanned set of maps, in the active slot of the active object."""
    form, paths = call.properties, call.paths
    whole, texels, effort, seed = form.use_whole_repeats, form.texels, form.effort, form.seed
    (across, down), width, evened = form.size, form.width, form.evened
    shared = takewhile(lambda row: len(set(row)) == 1, zip(*(words(path.stem) for path in paths), strict=False))
    name = " ".join(first for first, *_ in shared) or paths[0].stem

    def shown(item: bpy.types.Object, unmatched: tuple[Path, ...], maps: MaterialMaps, /) -> Generator[float, None, Outcome[OperatorResult]]:
        worn = yield from install_maps(bpy.context, maps, item, name=name, into=name, namespace=NAMESPACE)
        return worn.map(lambda _: Finished(reports=(_measured(maps), *(("INFO", f"{path.name} matches no map kind") for path in unmatched))))

    def solved(item: bpy.types.Object, unit: float, held: tuple[Exemplar, tuple[Path, ...]], /) -> Generator[float, None, Outcome[OperatorResult]]:
        exemplar, unmatched = held
        size = across * unit, down * unit
        plan = Synthesis(size=size, whole=whole, pitch=max(exemplar.pitch, max(size) / texels), effort=effort, seed=seed).solve((exemplar,))
        return (yield from chained(chained(plan, lambda laid: laid.raster().reading(), share=0.8), partial(shown, item, unmatched), share=0.95))

    def made(held: tuple[bpy.types.Object, bpy.types.Scene], /) -> Generator[float, None, Outcome[OperatorResult]]:
        item, stage = held
        unit = length_scale(stage.unit_settings)
        yield 0.0
        return (yield from continued(_exemplar(paths, width * unit, evened * unit), partial(solved, item, unit)))

    scene = option.of_optional(call.context.scene).to_result_with(lambda: Fault.of(Reason.ABSENT, call.context, member="scene"))
    return (yield from continued(combined(active_item(call.context), scene).outcome, made))


def _measured(maps: MaterialMaps, /) -> Report:
    """States the size a tile came out at, which whole courses decide."""
    rows, columns = maps.extent
    pitch = maps.pitch or 0.0
    return "INFO", f"The tile repeats every {columns * pitch:.3g} by {rows * pitch:.3g} m, in {columns} by {rows} texels"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["make_repeating_material"]
