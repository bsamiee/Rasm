"""Cryptomatte EXR finishing and layered document assembly."""

from collections.abc import Mapping
from functools import partial
from itertools import starmap
from pathlib import Path
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import mathutils
import numpy
from numpy.typing import NDArray

from rasm.addons.addon import Addon
from rasm.datablocks.errors import BlenderReason
from rasm.rasters.files.buffers import Depth, unassociated
from rasm.rasters.files.cryptomatte import Matte, ObjectMatte, Ranks
from rasm.rasters.files.documents import Document, LayerGroup, PixelLayer
from rasm.rasters.files.formats import Deflate, Storage
from rasm.rasters.files.multilayer import Multilayer, Pass, PassRole
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.render.capture.results import Finish
from rasm.render.delivery.exports import Layering
from rasm.render.files.passes import ROUTING
from rasm.render.files.written import Written
from rasm.render.paths.templates import OutputPath, ScenePaths, today
from rasm.render.view_layers.cryptomatte import located_matte
from rasm.render.view_layers.passes import CryptomatteKind
from rasm.render_jobs.outputs import Output

# --- [VALUES] ---------------------------------------------------------------------------

WHITE: Final = (1.0, 1.0, 1.0)

# --- [OPERATIONS] -----------------------------------------------------------------------


def exported(scene: bpy.types.Scene, file: Written, addon: Addon) -> Outcome[None]:
    """Writes one ID layer file per matte of a written multilayer file, a layer per name in its block's display color.

    An object outside the picture has an empty layer, so every frame of a sequence has the same ones. Each layer spans the frame, as Blender places a smaller one wrong.

    Returns:
        Ok(None), a `TAKEN` fault for a path equal to the source, or the faults of reading and writing each matte.
    """

    def painted(path: OutputPath, matte: Matte, layer: bpy.types.ViewLayer, entity: CryptomatteKind) -> Outcome[None]:
        spec = matte.file.parts[matte.ranks[0].part]

        def written(target: Path, ranks: Ranks) -> Outcome[Path]:
            colors, shown = display_colors(matte, entity), {held.name: held for held in ranks.shown()}

            def plane(held: Pass) -> Outcome[NDArray[numpy.float32]]:
                canvas = numpy.zeros((spec.height, spec.width, len(held.channels)), numpy.float32)
                seq.iter(lambda found: paint(canvas, found, colors.get(held.layer, WHITE)))(option.of_optional(shown.get(held.layer)).to_list())
                return Ok(canvas)

            layers = tuple((Pass(layer=name, channels=("R", "G", "B", "A"), role=PassRole.COLOR),) for name in matte.ids if name in colors or name in shown)
            storage = Storage(depth=Depth.HALF, compression=Some(Deflate()))
            return Multilayer.written(target, layers, storage, (spec.width, spec.height), addon.manifest.stamp, plane) if layers else Ok(target)

        suffix = (
            matte.view
            .or_else(file.view)
            .map(lambda name: option.of_optional(scene.render.views.get(name)).to_result_with(partial(Fault.of, Reason.ABSENT, scene.render.views, member=name)).map(lambda view: view.file_suffix))
            .default_value(Ok(""))
        )
        target = (
            suffix
            .bind(lambda ending: path.literal(layer.name, Output.MATTE, Some(entity.pass_name), scene.frame_current, suffix=Some(f"{ending}.exr")))
            .map(Path)
            .filter_with(lambda found: found != Path(file.path), lambda found: Fault.of(BlenderReason.TAKEN, found, member=file.path))
        )
        return target.bind(lambda found: matte.read().bind(partial(written, found))).map(lambda _: None)

    def matted(path: OutputPath, matte: Matte) -> Outcome[None]:
        return located_matte(scene, matte, file.layer).bind(lambda pair: painted(path, matte, *pair))

    return (
        combined(
            ScenePaths().bound(addon).bind(lambda pathed: pathed.path(scene, today())), Multilayer.read(Path(file.path)).bind(lambda frame: Matte.found(frame, header=next(iter(frame.parts.values()))))
        )
        .bind(lambda bound, mattes: accumulated(matted(bound, matte) for matte in mattes))
        .map(lambda _: None)
    )


def document(_addon: Addon, scene: bpy.types.Scene, frame: Multilayer, depth: Depth) -> Outcome[Document]:
    """Builds the ID document of a written frame, one layer group per matte and one layer per object in the picture, over its own rectangle in its block's display color."""
    first = next(iter(frame.parts.values()))

    def layered(matte: ObjectMatte, color: tuple[float, float, float]) -> Outcome[PixelLayer]:
        return combined(depth.coded(numpy.asarray(color, dtype=numpy.float32)), depth.coded(matte.coverage)).map(
            lambda coded, alpha: PixelLayer(name=matte.name, color=coded, alpha=alpha, origin=matte.origin)
        )

    def grouped(index: int, matte: Matte) -> Outcome[tuple[LayerGroup, Option[NDArray[numpy.float32]]]]:
        spec = matte.file.parts[matte.ranks[0].part]

        def assembled(entity: CryptomatteKind, ranks: Ranks) -> Outcome[tuple[LayerGroup, Option[NDArray[numpy.float32]]]]:
            colors = display_colors(matte, entity)
            rows = tuple((held, (shown.r, shown.g, shown.b)) for held in ranks.shown() for shown in (mathutils.Color(colors.get(held.name, WHITE)).from_scene_linear_to_srgb(),))
            composite = Some(numpy.zeros((spec.height, spec.width, 4), numpy.float32)) if index == 0 else NOTHING
            seq.iter(lambda canvas: seq.iter(lambda row: paint(canvas, *row))(rows))(composite.to_list())
            name = matte.view.map(lambda view: f"{matte.name} ({view})").default_value(matte.name)
            return accumulated(starmap(layered, rows)).map(lambda layers: (LayerGroup(name=name, visible=index == 0, layers=layers), composite))

        return combined(located_matte(scene, matte), matte.read()).bind(lambda pair, ranks: assembled(pair[1], ranks))

    def composed(groups: tuple[tuple[LayerGroup, Option[NDArray[numpy.float32]]], ...]) -> Outcome[Document]:
        composite = next((held for _, held in groups), NOTHING).default_with(lambda: numpy.zeros((first.height, first.width, 4), numpy.float32))
        return depth.coded(unassociated(composite)).map(
            lambda coded: Document(layers=tuple(group for group, _ in groups), composite=coded, colorspace="sRGB", density=scene.render.ppm_factor / scene.render.ppm_base)
        )

    return Matte.found(frame, header=first).bind(lambda mattes: accumulated(starmap(grouped, enumerate(mattes)))).bind(composed)


def display_colors(matte: Matte, entity: CryptomatteKind, /) -> Mapping[str, tuple[float, float, float]]:
    """Returns the scene-linear display color of each named object or material the file holds, those a collection instance places included."""
    match entity:
        case CryptomatteKind.MATERIAL:
            found = ((name, material.diffuse_color) for name in matte.ids if (material := bpy.data.materials.get(name)) is not None)
        case _:
            found = ((name, item.color) for name in matte.ids if (item := bpy.data.objects.get(name)) is not None)
    return {name: (color[0], color[1], color[2]) for name, color in found}


def paint(canvas: NDArray[numpy.float32], matte: ObjectMatte, color: tuple[float, float, float], /) -> None:
    """Adds an object's color to associated RGBA, by its coverage."""
    (left, top), (height, width) = matte.origin, matte.coverage.shape
    canvas[top : top + height, left : left + width] += matte.coverage[..., None] * numpy.asarray((*color, 1.0), dtype=numpy.float32)


# --- [COMPOSITION] ----------------------------------------------------------------------

ids_export: Final = Finish(run=exported, formats=frozenset({"OPEN_EXR_MULTILAYER"}))

matte_layering: Final = Layering(key=ROUTING.key, document=document)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ids_export", "matte_layering"]
