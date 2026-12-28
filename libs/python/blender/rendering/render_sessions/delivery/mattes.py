"""Cryptomatte EXR finishing and layered document assembly."""

from collections.abc import Callable
import functools
import itertools
from pathlib import Path
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
import mathutils
import numpy
from numpy.typing import NDArray

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.render_layers.pass_files import ROUTING
from rasm.datablocks.errors import BlenderReason
from rasm.rasters.files.buffers import Depth, unassociated
from rasm.rasters.files.cryptomatte import Matte
from rasm.rasters.files.documents import Document, LayerGroup, PixelLayer
from rasm.rasters.files.formats import Deflate, Storage
from rasm.rasters.files.multilayer import Multilayer, Pass, PassRole
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.render_jobs.outputs import Output
from rasm.render_outputs.files.receipts import Written
from rasm.render_outputs.paths.templates import OutputPath, ScenePaths, today
from rasm.render_outputs.view_layers.cryptomatte import located_matte, named_entities
from rasm.render_outputs.view_layers.passes import CryptomatteKind
from rasm.render_sessions.capture.results import Finish
from rasm.render_sessions.delivery.exports import Layering

# --- [OPERATIONS] -----------------------------------------------------------------------


def exported(scene: bpy.types.Scene, file: Written, identity: Identity) -> Outcome[None]:
    """Writes one ID layer file per matte of a written multilayer file, one layer per matte name a scene block colors, refusing a path equal to source."""

    def painted(path: OutputPath, matte: Matte, layer: bpy.types.ViewLayer, entity: CryptomatteKind) -> Outcome[str]:
        shown = {name: color for name, _, color in named_entities(layer, entity)}
        known = {name: shown[name] for name in matte.ids if name in shown}
        spec = matte.file.parts[matte.ranks[0].part]
        return (
            matte.view
            .or_else(file.view)
            .map(lambda name: option.of_optional(scene.render.views.get(name)).to_result_with(functools.partial(Fault.of, Reason.ABSENT, scene.render.views, member=name)).map(Some))
            .default_value(Ok(NOTHING))
            .bind(lambda view: path.literal(layer.name, Output.MATTE, Some(entity.pass_name), scene.frame_current, suffix=Some(f"{view.map(lambda held: held.file_suffix).default_value('')}.exr")))
            .map(str)
            .filter_with(lambda target: target != file.path, lambda target: Fault.of(BlenderReason.TAKEN, target, member=file.path))
            .bind(
                lambda target: matte.sampler().bind(
                    lambda coverage: Multilayer.written(
                        Path(target),
                        tuple((Pass(layer=name, channels=("R", "G", "B", "A"), role=PassRole.COLOR),) for name in known),
                        Storage(depth=Depth.HALF, compression=Some(Deflate())),
                        (spec.width, spec.height),
                        identity.manifest.stamp,
                        lambda held: Ok(coverage(frozenset({held.layer}))[..., None] * numpy.asarray((*known[held.layer], 1.0), dtype=numpy.float32)),
                    )
                )
            )
            .map(str)
        )

    def matted(path: OutputPath, matte: Matte) -> Outcome[str]:
        return located_matte(scene, matte, file.layer).bind(lambda pair: painted(path, matte, *pair))

    return (
        combined(
            ScenePaths().bound(identity).bind(lambda pathed: pathed.path(scene, today())),
            Multilayer.read(Path(file.path)).bind(lambda frame: Matte.found(frame, header=next(iter(frame.parts.values())))),
        )
        .bind(lambda bound, mattes: accumulated(matted(bound, matte) for matte in mattes))
        .map(lambda _: None)
    )


def document(_identity: Identity, scene: bpy.types.Scene, frame: Multilayer, depth: Depth) -> Outcome[Document]:
    """Builds the ID document of a written frame, one layer group per matte and one layer per matte name in its block's display color."""
    first = next(iter(frame.parts.values()))
    size = (first.height, first.width)

    def grouped(index: int, matte: Matte) -> Outcome[tuple[LayerGroup, Option[NDArray[numpy.float32]]]]:
        spec = matte.file.parts[matte.ranks[0].part]
        part_size = (spec.height, spec.width)

        def layered(name: str, color: tuple[float, float, float], plane: NDArray[numpy.float32]) -> Outcome[PixelLayer]:
            return combined(depth.coded(numpy.broadcast_to(numpy.asarray(color, dtype=numpy.float32), (*part_size, 3))), depth.coded(plane)).map(
                lambda coded, alpha: PixelLayer(name=name, color=coded, alpha=alpha)
            )

        def covered(layer: bpy.types.ViewLayer, entity: CryptomatteKind) -> Outcome[tuple[LayerGroup, Option[NDArray[numpy.float32]]]]:
            def assembled(coverage: Callable[[frozenset[str]], NDArray[numpy.float32]]) -> Outcome[tuple[LayerGroup, Option[NDArray[numpy.float32]]]]:
                rows = tuple(
                    (name, (shown.r, shown.g, shown.b), coverage(frozenset({name})))
                    for name, _, color in named_entities(layer, entity)
                    for shown in (mathutils.Color(color).from_scene_linear_to_srgb(),)
                )
                return accumulated(itertools.starmap(layered, rows)).map(
                    lambda layers: (
                        LayerGroup(name=matte.view.map(lambda view: f"{matte.name} ({view})").default_value(matte.name), visible=index == 0, layers=layers),
                        Some(sum((plane[..., None] * numpy.asarray((*color, 1.0), dtype=numpy.float32) for _, color, plane in rows), start=numpy.zeros((*part_size, 4), numpy.float32)))
                        if index == 0
                        else NOTHING,
                    )
                )

            return matte.sampler().bind(assembled)

        return located_matte(scene, matte).bind(lambda pair: covered(*pair))

    return Matte.found(frame, header=first).bind(
        lambda mattes: accumulated(itertools.starmap(grouped, enumerate(mattes))).bind(
            lambda groups: depth.coded(unassociated(next((composite for _, composite in groups), NOTHING).default_with(lambda: numpy.zeros((*size, 4), numpy.float32)))).map(
                lambda composite: Document(layers=tuple(group for group, _ in groups), composite=composite, colorspace="sRGB", density=scene.render.ppm_factor / scene.render.ppm_base)
            )
        )
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

ids_export: Final = Finish(run=exported, formats=frozenset({"OPEN_EXR_MULTILAYER"}))

matte_layering: Final = Layering(key=ROUTING.key, document=document)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["document", "exported", "ids_export", "matte_layering"]
