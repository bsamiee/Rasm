"""Commands that make a material from picture files: a texture set as it is, or one that repeats from pictures of a surface."""

from collections.abc import Generator, Iterable
from contextlib import ExitStack
from functools import partial
from itertools import chain, takewhile
import math
from pathlib import Path
from typing import Annotated

import bpy
from expression import Ok
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.operators.files import OpenFiles
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult, Report
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.values import length_scale
from rasm.image_data.images import IMAGE_EXTENSIONS
from rasm.materials.baking.positions import unfold
from rasm.materials.baking.surfaces import install_maps, PACKED_TEXELS, texture_folder
from rasm.materials.designs.materials import active_item
from rasm.materials.designs.trees import NAMESPACE
from rasm.materials.slots import assign_material
from rasm.materials.surfaces.outputs import install_surface
from rasm.materials.texture_maps.sets import Textured
from rasm.nodes.trees.editing import emptied
from rasm.records.faults import completed, Outcome
from rasm.records.names import label, words
from rasm.records.progress import chained, continued
from rasm.records.transactions import commit
from rasm.textures.materials.maps import MaterialFile, MaterialMaps, OpenPBR
from rasm.textures.materials.texture_sets import TextureSet
from rasm.textures.synthesis.exemplars import Exemplar
from rasm.textures.synthesis.plans import PatchPlan
from rasm.textures.synthesis.solver import Synthesis

# --- [TYPES] ----------------------------------------------------------------------------


class TextureImport(bpy.types.PropertyGroup):
    """Texture placement and relief controls in the file browser."""

    openpbr: Annotated[bool, bpy.props.BoolProperty(name="OpenPBR", description="Use OpenPBR shading and native map values in place of Principled BSDF", default=True)]
    projection: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Projection",
            items=enum_items(item for item in Descriptor.of(bpy.types.ShaderNodeTexImage, "projection", bpy.types.EnumProperty).prop.enum_items if item.identifier in {"FLAT", "BOX"}),
            default="FLAT",
        ),
    ]
    projection_blend: Annotated[float, bpy.props.FloatProperty(name="Box Blend", min=0.0, max=1.0, subtype="FACTOR")]
    uv_map: Annotated[str, bpy.props.StringProperty(name="UV Map", description="UV layer used by image sampling and tangent normals")]
    repeat: Annotated[tuple[float, float], bpy.props.FloatVectorProperty(name="Repeat", size=2, default=(1.0, 1.0))]
    opacity_channel: Annotated[str, bpy.props.EnumProperty(name="Opacity Channel", items=enum_items((channel, channel, None) for channel in ("Color", "Alpha")), default="Color")]
    deform: Annotated[bool, bpy.props.BoolProperty(name="Displacement", description="Use the selected height map for material displacement")]
    displacement_scale: Annotated[float, bpy.props.FloatProperty(name="Scale", subtype="DISTANCE", default=1.0)]
    midlevel: Annotated[float, bpy.props.FloatProperty(name="Midlevel", description="Texture value at rest", default=0.5)]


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


def _shared_name(paths: Iterable[Path], /) -> str:
    """Words the names of some files open with, blank where they share none."""
    shared = takewhile(lambda row: len(set(row)) == 1, zip(*(words(path.stem) for path in paths), strict=False))
    return " ".join(first for first, *_ in shared)


def _unmatched(paths: Iterable[Path], /) -> tuple[Report, ...]:
    return tuple(("INFO", f"{path.name} matches no map kind") for path in paths)


# --- [TEXTURE_SETS]


def _texture_controls(layout: bpy.types.UILayout, context: bpy.types.Context, setup: TextureImport, _addon: Addon, /) -> None:
    layout.prop(setup, "openpbr")
    layout.prop(setup, "projection")
    match setup.projection, context.active_object:
        case "BOX", _:
            layout.prop(setup, "projection_blend")
        case _, bpy.types.Object(data=bpy.types.Mesh() as mesh):
            layout.prop_search(setup, "uv_map", mesh, "uv_layers")
        case _:
            layout.prop(setup, "uv_map")
    layout.prop(setup, "repeat")
    layout.prop(setup, "opacity_channel")
    layout.prop(setup, "deform")
    relief = layout.column()
    relief.enabled = setup.deform
    relief.prop(setup, "displacement_scale")
    relief.prop(setup, "midlevel")


@Operator.of(TextureImport, condition=ACTIVE_OBJECT, invoke=OpenFiles[TextureImport](extensions=IMAGE_EXTENSIONS), draw=_texture_controls)
def import_texture_set(call: Call[TextureImport]) -> Outcome[OperatorResult]:
    """Shade the active object with the texture files chosen, a new material named by the words their names share. An object without a UV map gets one."""

    def assigned(found: Textured, unmatched: tuple[Path, ...]) -> Outcome[OperatorResult]:
        if not found.maps:
            return Ok(Cancelled(reason="No chosen file matches a map kind"))
        form = call.properties
        chosen = {name: getattr(form, name) for name in ("openpbr", "projection", "projection_blend", "uv_map", "opacity_channel", "midlevel")}
        setup = msgspec.structs.replace(found, **chosen, repeat=(form.repeat[0], form.repeat[1]), displacement_scale=form.displacement_scale if form.deform else None)
        name = _shared_name(path for path in call.paths if path not in unmatched) or label(setup.ownership.key)

        def shaded(rollback: ExitStack, item: bpy.types.Object, /) -> Outcome[None]:
            chart = form.uv_map if form.projection == "BOX" else unfold(rollback, call.context, item, item, form.uv_map, repeats=True)
            laid = setup if isinstance(item.data, bpy.types.Mesh) and chart in item.data.uv_layers else msgspec.structs.replace(setup, uv_map=chart)
            made = setup.ownership.acquire(call.addon.manifest.id, lambda: bpy_call(name, bpy.data.materials.new, name).bind(emptied), scope=rollback)
            surfaced = made.bind(lambda material: install_surface(material, laid.outputs(), call.addon.manifest.id, method="BOTH" if form.deform else None, scope=rollback))
            return surfaced.bind(partial(assign_material, rollback, item))

        with ExitStack() as rollback:
            return commit(active_item(call.context).bind(lambda item: bpy_call(item, shaded, rollback, item).bind(lambda held: held)).map(lambda _: Finished(reports=_unmatched(unmatched))), rollback)

    return Textured.from_paths(call.paths).bind(lambda found: assigned(*found))


# --- [REPEATING_TILES]


def _tile_controls(layout: bpy.types.UILayout, _context: bpy.types.Context, form: RepeatingTile, _addon: Addon, /) -> None:
    layout.use_property_split = True
    seq.iter(partial(layout.prop, form))(("width", "size", "use_whole_repeats", "texels", "evened", "effort", "seed"))


def _exemplars(paths: tuple[Path, ...], width: float, evened: float, /) -> Outcome[tuple[tuple[Exemplar, tuple[Path, ...]], ...]]:
    """Reads the maps of a surface `width` meters across, with the files whose names tell none, or each file as a photograph of it where no name tells any."""

    def sized(textures: TextureSet, /) -> Outcome[tuple[Exemplar, tuple[Path, ...]]]:
        columns, rows = textures.native
        return msgspec.structs.replace(textures, size=(width, width * rows / columns)).maps().map(lambda maps: (Exemplar(maps=maps, evened=evened or None), textures.unmatched))

    sets = TextureSet.read(paths).map(lambda found: (found,)).or_else_with(lambda _: completed(TextureSet.read((path,)) for path in paths))
    return sets.bind(lambda found: completed(map(sized, found)))


@Operator.of(RepeatingTile, condition=ACTIVE_OBJECT, invoke=OpenFiles[RepeatingTile](extensions=IMAGE_EXTENSIONS), draw=_tile_controls, icon="TEXTURE")
def make_repeating_material(call: Call[RepeatingTile]) -> Generator[float, None, Outcome[OperatorResult]]:
    """Makes a material that repeats without a seam from photographs or a scanned set of maps, in the active slot of the active object."""
    form, paths = call.properties, call.paths
    whole, texels, effort, seed = form.use_whole_repeats, form.texels, form.effort, form.seed
    (across, down), width, evened = form.size, form.width, form.evened
    name = _shared_name(paths) or paths[0].stem

    def solved(item: bpy.types.Object, unit: float, held: tuple[tuple[Exemplar, tuple[Path, ...]], ...], /) -> Generator[float, None, Outcome[OperatorResult]]:
        exemplars, size = tuple(exemplar for exemplar, _ in held), (across * unit, down * unit)
        pitch, properties = max(min(exemplar.pitch for exemplar in exemplars), max(size) / texels), OpenPBR.properties(exemplars[0].maps.listing)

        def formed(folder: Path | None, plan: PatchPlan, /) -> Generator[float, None, Outcome[MaterialMaps | dict[int, MaterialFile]]]:
            raster = plan.raster(exemplars)
            if folder is None:
                return (yield from raster.reading(properties))
            path = folder / f"{bpy.path.clean_name(name)}.exr"
            written = yield from MaterialMaps.stream(path, raster.shape, lambda window: raster.reading(properties, window=window), repeats=raster.repeats)
            return written.bind(MaterialFile.read).map(lambda file: {1001: file})

        def shown(maps: MaterialMaps | dict[int, MaterialFile], /) -> Generator[float, None, Outcome[OperatorResult]]:
            worn = yield from install_maps(bpy.context, maps, item, name=name, into=name, namespace=NAMESPACE)
            measured = _measured(maps if isinstance(maps, MaterialMaps) else maps[1001].summary)
            return worn.map(lambda _: Finished(reports=(measured, *_unmatched(chain.from_iterable(unmatched for _, unmatched in held)))))

        def laid(folder: Path | None, /) -> Generator[float, None, Outcome[OperatorResult]]:
            plan = Synthesis(size=size, whole=whole, pitch=pitch, effort=effort, seed=seed).solve(exemplars)
            return (yield from chained(chained(plan, partial(formed, folder), share=0.8), shown, share=0.95))

        return (yield from continued(Ok(None) if math.prod(size) <= PACKED_TEXELS * pitch**2 else texture_folder(), laid))

    def made(item: bpy.types.Object, /) -> Generator[float, None, Outcome[OperatorResult]]:
        unit = length_scale(call.context.scene)
        yield 0.0
        return (yield from continued(_exemplars(paths, width * unit, evened * unit), partial(solved, item, unit)))

    return (yield from continued(active_item(call.context), made))


def _measured(maps: MaterialMaps, /) -> Report:
    """States the size a tile came out at, which whole courses decide."""
    rows, columns = maps.extent
    pitch = maps.pitch or 0.0
    return "INFO", f"The tile repeats every {columns * pitch:.3g} by {rows * pitch:.3g} m, in {columns} by {rows} texels"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["import_texture_set", "make_repeating_material"]
