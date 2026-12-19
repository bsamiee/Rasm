"""Cryptomatte colors, file exports, and layered documents."""

from enum import auto, Enum
import functools
import itertools
from pathlib import Path
from typing import Annotated, Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
import mathutils
import numpy
from numpy.typing import NDArray

from rasm.imaging.files.buffers import Depth, unassociated
from rasm.imaging.files.documents import Document, LayerGroup, PixelLayer
from rasm.imaging.files.formats import Deflate, Storage
from rasm.imaging.files.multilayer import Matte, Multilayer, Pass, PassRole
from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, Reason
from rasm.rendering.outputs import Output

from ...data.lifecycle.identity import Identity
from ...data.rna.enums import enum_choices
from ...errors import HostReason
from ..outputs.paths import OutputPath, ScenePaths, today
from ..outputs.receipts import Written
from ..outputs.results import Finish
from .passes import CryptomatteKind, layer_of


class Recolor(Enum):
    """Colors an ID recolor writes onto layer names."""

    SPREAD = auto()
    SHUFFLE = auto()


class Recoloring(bpy.types.PropertyGroup):
    """Colors an ID recolor writes."""

    mode: Annotated[str, bpy.props.EnumProperty(name="Colors", description="Evenly spaced hues, or the held colors shuffled among names", items=enum_choices(Recolor))]


def named_entities(layer: bpy.types.ViewLayer, entity: CryptomatteKind) -> tuple[tuple[str, bpy.types.Object | bpy.types.Material, tuple[float, float, float]], ...]:
    """Returns name, block, and scene-linear color per Cryptomatte name of a layer in name order."""
    shown = (item for item in layer.objects if not item.hide_render and item.data is not None)
    roots: dict[bpy.types.Object, bpy.types.Object] = {}

    def root(item: bpy.types.Object) -> bpy.types.Object:
        def climb(current: Option[bpy.types.Object], _: None) -> Option[bpy.types.Object]:
            return current.filter(lambda parent: parent not in roots).bind(lambda parent: option.of_optional(parent.parent))

        ancestors = itertools.accumulate(itertools.repeat(None), climb, initial=Some(item))
        path = tuple(parent for ancestor in itertools.takewhile(option.is_some, ancestors) for parent in ancestor.to_list())
        top = roots.get(path[-1], path[-1])
        roots.update(dict.fromkeys(path, top))
        return top

    blocks: dict[str, bpy.types.Object | bpy.types.Material]
    match entity:
        case CryptomatteKind.OBJECT:
            blocks = {item.name: item for item in shown}
        case CryptomatteKind.ASSET:
            blocks = {top.name: top for top in map(root, shown)}
        case _:
            blocks = {held.name: held for held in ((layer.material_override,) if layer.material_override else (slot.material for item in shown for slot in item.material_slots if slot.material))}
    return tuple(
        (name, block, (float(red), float(green), float(blue)))
        for name, block in sorted(blocks.items())
        for red, green, blue, _ in (numpy.asarray(block.diffuse_color if isinstance(block, bpy.types.Material) else block.color),)
    )


def located_matte(scene: bpy.types.Scene, matte: Matte, layer: Option[str] = NOTHING) -> Outcome[tuple[bpy.types.ViewLayer, CryptomatteKind]]:
    """Resolves the matte's native namespace, or a routed file's known layer and bare pass name."""
    owner, _, bare = matte.name.rpartition(".")
    absent = functools.partial(Fault.of, Reason.ABSENT, matte.file.path, member=matte.name)
    return (
        layer
        .map(lambda name: layer_of(scene, name))
        .default_with(lambda: layer_of(scene, owner).map_error(lambda _: absent()))
        .filter_with(lambda held: owner in {"", held.name}, lambda _: absent())
        .bind(lambda held: CryptomatteKind.named(bare).to_result_with(absent).map(lambda entity: (held, entity)))
    )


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
            .filter_with(lambda target: target != file.path, lambda target: Fault.of(HostReason.TAKEN, target, member=file.path))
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

    return joined(
        lambda bound, mattes: accumulated(matted(bound, matte) for matte in mattes),
        ScenePaths().bound(identity).bind(lambda pathed: pathed.path(scene, today())),
        Multilayer.read(Path(file.path)).bind(lambda frame: Matte.found(frame, header=next(iter(frame.parts.values())))),
    ).map(lambda _: None)


def document(_identity: Identity, scene: bpy.types.Scene, frame: Multilayer, depth: Depth) -> Outcome[Document]:
    """Builds the ID document of a written frame, one layer group per matte and one layer per matte name in its block's display color."""
    first = next(iter(frame.parts.values()))
    size = (first.height, first.width)

    def grouped(index: int, matte: Matte) -> Outcome[tuple[LayerGroup, Option[NDArray[numpy.float32]]]]:
        spec = matte.file.parts[matte.ranks[0].part]
        part_size = (spec.height, spec.width)

        def covered(layer: bpy.types.ViewLayer, entity: CryptomatteKind) -> Outcome[tuple[tuple[str, tuple[float, float, float], NDArray[numpy.float32]], ...]]:
            return matte.sampler().map(
                lambda coverage: tuple(
                    (name, (shown.r, shown.g, shown.b), coverage(frozenset({name})))
                    for name, _, color in named_entities(layer, entity)
                    for shown in (mathutils.Color(color).from_scene_linear_to_srgb(),)
                )
            )

        def layered(name: str, color: tuple[float, float, float], plane: NDArray[numpy.float32]) -> Outcome[PixelLayer]:
            return combined(
                lambda coded, alpha: PixelLayer(name=name, color=coded, alpha=alpha), depth.coded(numpy.broadcast_to(numpy.asarray(color, dtype=numpy.float32), (*part_size, 3))), depth.coded(plane)
            )

        return located_matte(scene, matte).bind(
            lambda pair: covered(*pair).bind(
                lambda rows: accumulated(itertools.starmap(layered, rows)).map(
                    lambda layers: (
                        LayerGroup(name=matte.view.map(lambda view: f"{matte.name} ({view})").default_value(matte.name), visible=index == 0, layers=layers),
                        Some(sum((plane[..., None] * numpy.asarray((*color, 1.0), dtype=numpy.float32) for _, color, plane in rows), start=numpy.zeros((*part_size, 4), numpy.float32)))
                        if index == 0
                        else NOTHING,
                    )
                )
            )
        )

    return Matte.found(frame, header=first).bind(
        lambda mattes: accumulated(itertools.starmap(grouped, enumerate(mattes))).bind(
            lambda groups: depth.coded(unassociated(next((composite for _, composite in groups), NOTHING).default_with(lambda: numpy.zeros((*size, 4), numpy.float32)))).map(
                lambda composite: Document(layers=tuple(group for group, _ in groups), composite=composite, colorspace="sRGB", density=scene.render.ppm_factor / scene.render.ppm_base)
            )
        )
    )


ids_export: Final = Finish(run=exported, formats=frozenset({"OPEN_EXR_MULTILAYER"}))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Recolor", "Recoloring", "document", "ids_export", "named_entities"]
