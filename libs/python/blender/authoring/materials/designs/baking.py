"""Commands that bake an object, export what it wears and show baked maps on one."""

from collections.abc import Callable, Collection, Generator
from functools import partial
from pathlib import Path
import re
from tempfile import TemporaryDirectory
from typing import Annotated, Final

import bpy
from expression import Error, Ok, option
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.operators.files import OpenFiles, OpenFolder, SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT
from rasm.datablocks.rna.enums import enum_items
from rasm.materials.baking.nodes import node_losses
from rasm.materials.baking.objects import ObjectBake
from rasm.materials.baking.surfaces import install_maps, ShownMaps
from rasm.materials.designs.definitions import Offered
from rasm.materials.designs.live import copied_material, LIVE
from rasm.materials.designs.materials import MaterialDesign, scene_unit
from rasm.materials.designs.trees import NAMESPACE
from rasm.materials.designs.work import in_steps, LIBRARY, Steps
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.names import label
from rasm.records.progress import chained, portion
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.maps import MaterialFile, MaterialMaps
from rasm.textures.materials.profiles import Delivery, TextureProfile
from rasm.textures.materials.programs import Tile

# --- [VALUES] ---------------------------------------------------------------------------

_EXR: Final = ".exr"
_TILED: Final = re.compile(r"(?P<stem>.+)\.(?P<tile>1\d{3})")

# --- [TYPES] ----------------------------------------------------------------------------


class BakeChoices(bpy.types.PropertyGroup):
    """What one press of a bake button asks for."""

    draft: Annotated[bool, bpy.props.BoolProperty(name="Draft", description="Bake one quarter of the rows and columns", options={"SKIP_SAVE"})]
    use_active_slot: Annotated[
        bool, bpy.props.BoolProperty(name="Active Slot", description="Bake the material of the active slot alone, in place of every one that has a design", options={"SKIP_SAVE"})
    ]
    advance: Annotated[bool, bpy.props.BoolProperty(name="Next Sample", description="Shift the origin of the active material by its width", options={"SKIP_SAVE"})]


class ReceivingMap(bpy.types.PropertyGroup):
    """The receiving UV map on the evaluated mesh."""

    uv_map: Annotated[str, bpy.props.StringProperty(name="UV Map", description="Blank uses the stored map or the active one", options={"SKIP_SAVE"})]


class SetChoices(bpy.types.PropertyGroup):
    """Program and size of an exported texture set."""

    profile: Annotated[str, bpy.props.EnumProperty(name="Files for", items=enum_items((name, label(name), "") for name in TextureProfile.named()))]
    texels: Annotated[int, bpy.props.IntProperty(name="Texels", description="Side of the images", min=16, soft_min=256, soft_max=8192, max=16384, default=Tile().shape[1])]
    use_object: Annotated[
        bool,
        bpy.props.BoolProperty(
            name="Object", description="Bake every material of the active object with its bake settings, those without a design from their shader nodes, in place of a repeating tile"
        ),
    ]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [OBJECTS]


def receiving_maps(layout: bpy.types.UILayout, context: bpy.types.Context, holder: MaterialDesign | ReceivingMap, /) -> None:
    """Offers the UV maps of the evaluated mesh, those a modifier makes included."""
    item = context.active_object
    data = item.evaluated_get(context.evaluated_depsgraph_get()).data if item is not None else None
    if isinstance(data, bpy.types.Mesh):
        layout.prop_search(holder, "uv_map", data, "uv_layers")


def _designed(material: bpy.types.Material | None, /) -> bool:
    return material is not None and MaterialDesign.of(material).map(lambda design: design.design_tree is not None).default_value(value=False)


def _active_bake(call: Call, slots: Callable[[bpy.types.Object], Collection[int] | None] = lambda _item: None, /) -> Outcome[ObjectBake]:
    """Reads the active object with everything it wears, or with the slots chosen on it, and opens the shader library where a design needs it."""

    def read(item: bpy.types.Object, /) -> Outcome[ObjectBake]:
        library: Outcome[MaterialLibrary | None] = LIBRARY[call.addon].library() if any(_designed(slot.material) for slot in item.material_slots) else Ok(None)
        return library.bind(lambda held: ObjectBake.of(bpy.context, item, held, slots=slots(item)))

    return option.of_optional(call.context.active_object).to_result_with(lambda: Fault.of(Reason.ABSENT, call.context, member="active object")).bind(read)


def _shown(shown: ShownMaps, losses: tuple[Fault, ...] = (), /) -> Finished:
    """Tells the artist which materials other objects keep as they were, and what the object cannot show."""
    return Finished(reports=tuple(("INFO", copied_material(pair)) for pair in shown.apart.items()), skipped=losses)


# --- [COMMANDS]


@Operator.of(BakeChoices, condition=ACTIVE_OBJECT & Offered(), icon="RENDER_STILL")
@in_steps
def bake_material_design(call: Call[BakeChoices]) -> Outcome[Steps]:
    """Bakes every design the active object wears and shows it on the object, with the controls as they stand."""
    form = call.properties
    draft, active = form.draft, form.use_active_slot or form.advance

    def chosen(item: bpy.types.Object, /) -> tuple[int, ...]:
        return tuple(index for index, slot in enumerate(item.material_slots) if _designed(slot.material) and (not active or index == item.active_material_index))

    def advanced(design: MaterialDesign, /) -> Outcome[None]:
        unit = scene_unit(call.context)
        width = LIBRARY[call.addon].library().bind(lambda library: design.repeating(library, unit)).map(lambda held: held.width / unit)
        return width.map(lambda shift: setattr(design, "origin", (design.origin[0] + shift, *design.origin[1:])))

    def steps(bake: ObjectBake, /) -> Steps:
        identity = bake.identity().default_value("")
        shown = yield from bake.show()

        def noted(held: ShownMaps, /) -> Finished:
            LIVE[call.addon].note(bake.item, held, identity, in_place=len(bake.tiles) > 1)
            return _shown(held, bake.losses)

        return shown.map(noted)

    moved = MaterialDesign.active(call.context).bind(advanced) if form.advance else Ok(None)
    return moved.bind(lambda _: _active_bake(call, chosen)).map(lambda bake: steps(bake.draft if draft else bake))


@Operator.of(condition=ACTIVE_OBJECT, icon="NODE_MATERIAL")
@in_steps
def bake_shader_nodes(call: Call) -> Outcome[Steps]:
    """Bakes the shader nodes of the active object's materials to images, each shown on a new material that bakes the same nodes again. The nodes stay on the materials they are in."""

    def steps(bake: ObjectBake, /) -> Steps:
        return (yield from bake.show()).map(lambda shown: _shown(shown, bake.losses))

    return _active_bake(call, lambda item: tuple(index for index, slot in enumerate(item.material_slots) if slot.material is not None and not _designed(slot.material))).map(steps)


def _set_controls(layout: bpy.types.UILayout, _context: bpy.types.Context, form: SetChoices, _addon: Addon, /) -> None:
    seq.iter(partial(layout.prop, form))(("profile", "use_object", *(() if form.use_object else ("texels",))))


def _packed(profile: TextureProfile, path: Path, folder: Path, stem: str, /) -> Generator[float, None, Outcome[Delivery]]:
    match MaterialFile.read(path):
        case Ok(file):
            return (yield from profile.write(file, folder, stem))
        case Error(faults):
            return Error(faults)


@Operator.of(SetChoices, invoke=OpenFolder(), draw=_set_controls, icon="EXPORT")
@in_steps
def export_material_textures(call: Call[SetChoices]) -> Outcome[Steps]:
    """Writes the requested packed files and their MaterialX network."""
    form, folder = call.properties, call.paths[0]
    profile, texels = TextureProfile.named()[form.profile], form.texels

    def finished(delivery: Outcome[Delivery], unread: tuple[str, ...] = (), /) -> Outcome[OperatorResult]:
        kept = tuple(("WARNING", f"A repeating set has no mesh to read {name} from, so what follows it keeps its own value") for name in unread)
        return delivery.map(lambda held: msgspec.structs.replace(Finished.wrote(held.paths), reports=(*Finished.wrote(held.paths).reports, *kept), skipped=held.losses))

    def repeating(library: MaterialLibrary, design: MaterialDesign, /) -> Steps:
        material, unread = design.id_data, design.required.map(lambda tree: tuple(sorted(tree.attributes))).default_value(())
        match design.tile(library, scene_unit(bpy.context), texels=texels):
            case Ok(raster):
                stem = bpy.path.clean_name(material.name)
                with TemporaryDirectory(dir=folder, prefix=".", ignore_cleanup_errors=True) as held:
                    formed = MaterialMaps.stream(Path(held) / f"{stem}{_EXR}", raster.shape, lambda window: raster.reading(window=window), repeats=raster.repeats)
                    delivery = yield from chained(formed, lambda path: _packed(profile, path, folder, stem), share=0.8)
                return finished(delivery, unread)
            case Error(faults):
                return Error(faults)

    def worn(bake: ObjectBake, /) -> Steps:
        stem, delivered, lost = bpy.path.clean_name(bake.item.name), list[Outcome[Delivery]](), node_losses(bake.nodes.values())
        with TemporaryDirectory(dir=folder, prefix=".", ignore_cleanup_errors=True) as held:
            baked = yield from portion(bake.write(Path(held), name=stem), start=0.0, share=0.8)
            if isinstance(baked, Error):
                return Error(baked.error)
            for index, (tile, file) in enumerate(baked.ok.items()):
                written = profile.write(file, folder, stem if len(baked.ok) == 1 else f"{stem}.{tile}")
                delivered.append((yield from portion(written, start=0.8 + 0.2 * index / len(baked.ok), share=0.2 / len(baked.ok))))
        return finished(completed(delivered).map(lambda held: Delivery(tuple(path for one in held for path in one.paths), (*lost, *(loss for one in held for loss in one.losses)))))

    if form.use_object:
        return _active_bake(call).map(worn)
    return LIBRARY[call.addon].library().bind(lambda library: MaterialDesign.active(call.context).map(partial(repeating, library)))


@Operator.of(condition=ACTIVE_OBJECT, invoke=SaveFile(extensions=lambda _: (_EXR,)), icon="EXPORT")
@in_steps
def export_material_atlas(call: Call) -> Outcome[Steps]:
    """Writes everything the active object wears as full-precision material properties, one file for each UDIM tile."""
    path = call.paths[0]

    def steps(bake: ObjectBake, /) -> Steps:
        written = yield from bake.write(path.parent, name=path.stem)
        return written.map(lambda held: msgspec.structs.replace(Finished.wrote(file.file.path for file in held.values()), skipped=node_losses(bake.nodes.values())))

    return _active_bake(call).map(steps)


@Operator.of(
    ReceivingMap, condition=ACTIVE_OBJECT, invoke=OpenFiles[ReceivingMap](extensions=lambda _: (_EXR,)), draw=lambda layout, context, form, _addon: receiving_maps(layout, context, form), icon="IMPORT"
)
@in_steps
def import_material_atlas(call: Call[ReceivingMap]) -> Outcome[Steps]:
    """Shows EXR material planes on the active object, on their recorded UV map or the selected one. Tiles of one set show together."""
    tiled = {int(found["tile"]): (path, found["stem"]) for path in call.paths if (found := _TILED.fullmatch(path.stem)) is not None}
    paths, uv_map = call.paths, call.properties.uv_map
    whole = len(tiled) != len(paths)
    name = paths[0].stem if whole else next(stem for _, stem in tiled.values())

    def steps(item: bpy.types.Object, /) -> Steps:
        files = MaterialMaps.read(paths[0]) if whole else completed(MaterialFile.read(path).map(lambda file, tile=tile: (tile, file)) for tile, (path, _) in tiled.items()).map(dict)
        match files:
            case Ok(held):
                return (yield from install_maps(bpy.context, held, item, name=name, into=name, uv_map=uv_map, namespace=NAMESPACE)).map(_shown)
            case Error(faults):
                return Error(faults)

    return option.of_optional(call.context.active_object).to_result_with(lambda: Fault.of(Reason.ABSENT, call.context, member="active object")).map(steps)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
