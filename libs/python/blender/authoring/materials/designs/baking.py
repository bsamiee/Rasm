"""Commands that bake objects, export what they wear and show baked maps on one."""

from collections.abc import Callable, Generator, Iterable
from functools import partial
from pathlib import Path
import re
from tempfile import TemporaryDirectory
from typing import Annotated, Final

import bpy
from expression import Ok
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.operators.files import OpenFiles, OpenFolder, SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.values import length_scale
from rasm.materials.baking.objects import ObjectBake
from rasm.materials.baking.surfaces import install_maps, ShownMaps
from rasm.materials.designs.definitions import LIBRARY
from rasm.materials.designs.live import copied_material, LIVE, wearers
from rasm.materials.designs.materials import active_item, MaterialDesign
from rasm.materials.designs.trees import NAMESPACE
from rasm.records.faults import combined, completed, Fault, keyed, Outcome
from rasm.records.names import label
from rasm.records.progress import chained, continued, portion
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.maps import MaterialFile, MaterialMaps
from rasm.textures.materials.profiles import Delivery, TextureProfile
from rasm.textures.materials.programs import Raster, Tile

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
    use_wearers: Annotated[
        bool, bpy.props.BoolProperty(name="Every Object", description="Bake every object of the scene that shows an older state of its designs, in place of the active one", options={"SKIP_SAVE"})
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


def _read(addon: Addon, item: bpy.types.Object, chosen: Callable[[bpy.types.Material], bool] | None = None, /) -> Outcome[ObjectBake]:
    """Reads an object with everything it wears, or with the materials chosen, and opens the shader library where a design needs it."""
    library: Outcome[MaterialLibrary | None] = LIBRARY[addon]() if any(_designed(slot.material) for slot in item.material_slots) else Ok(None)
    return library.bind(lambda held: ObjectBake.of(bpy.context, item, held, slots=chosen))


def _shown(shown: ShownMaps, losses: tuple[Fault, ...] = (), /) -> OperatorResult:
    """Tells the artist which materials other objects keep as they were, and what the maps leave out."""
    return Finished(reports=tuple(("INFO", copied_material(pair)) for pair in shown.apart.items()), skipped=losses)


# --- [BAKES]


@Operator.of(BakeChoices, condition=ACTIVE_OBJECT, icon="RENDER_STILL")
def bake_materials(call: Call[BakeChoices]) -> Generator[float, None, Outcome[OperatorResult]]:
    """Bakes every design the active object wears and shows it with the controls as they stand. Where the active material has no design, its shader nodes and those of the others are baked, each shown on a new material that bakes them again."""
    form, live, unit = call.properties, LIVE[call.addon], length_scale(call.context.scene)
    draft, active, stale = form.draft, form.use_active_slot or form.advance, form.use_wearers

    def advanced(design: MaterialDesign, /) -> Outcome[None]:
        width = LIBRARY[call.addon]().bind(lambda library: design.repeating(library, unit)).map(lambda held: held.width / unit)
        return width.map(lambda shift: setattr(design, "origin", (design.origin[0] + shift, *design.origin[1:])))

    def charts(item: bpy.types.Object, /) -> tuple[str | None, ...]:
        """UV maps the designs of an object ask for, a bake for each, or `None` for one of its shader nodes."""
        worn = dict.fromkeys(slot.material for slot in item.material_slots if slot.material is not None and (not active or slot.material == item.active_material))
        designs = tuple(design for material in worn if _designed(material) for design in MaterialDesign.of(material).to_option().to_list())
        nodes = not stale and (not designs or (item.active_material is not None and not _designed(item.active_material)))
        return (None,) if nodes else tuple(dict.fromkeys(design.uv_map for design in designs))

    def chosen(item: bpy.types.Object, uv_map: str | None, material: bpy.types.Material, /) -> bool:
        asked = MaterialDesign.of(material).map(lambda design: design.uv_map).default_value("") if _designed(material) else None
        return asked == uv_map and (not active or material == item.active_material)

    def shown(items: tuple[bpy.types.Object, ...], /) -> Generator[float, None, Outcome[OperatorResult]]:
        answers, parts = list[Outcome[OperatorResult]](), tuple((item, uv_map) for item in items for uv_map in charts(item))
        for index, (item, uv_map) in enumerate(parts):
            read = _read(call.addon, item, partial(chosen, item, uv_map))
            answers.append((yield from portion(continued(read, baked), start=index / len(parts), share=1.0 / len(parts))))
        reports = tuple(entry for answer in answers for done in answer.to_option().to_list() if isinstance(done, Finished) for entry in done.reports)
        return answers[0] if len(answers) == 1 else Finished.of(answers, unchanged="No object shows a design", reports=reports)

    def baked(whole: ObjectBake, /) -> Generator[float, None, Outcome[OperatorResult]]:
        bake, item = whole.draft if draft else whole, whole.unwrapped.receiver
        identity = bake.identity().default_value("")
        if stale and live.shows(item) == identity:
            return Ok(Finished())
        shown = yield from bake.show()
        for held in shown.to_option().to_list() if identity else ():
            live.note(item, held, identity, in_place=bake.filed)
        return shown.map(lambda held: _shown(held, bake.losses))

    moved = MaterialDesign.active(call.context).bind(advanced) if form.advance else Ok(None)
    items = Ok(wearers(call.context)) if stale else active_item(call.context).map(lambda item: (item,))
    return (yield from continued(moved.bind(lambda _: items), shown))


# --- [FILES]


def _set_controls(layout: bpy.types.UILayout, _context: bpy.types.Context, form: SetChoices, _addon: Addon, /) -> None:
    seq.iter(partial(layout.prop, form))(("profile", "use_object", *(() if form.use_object else ("texels",))))


@Operator.of(SetChoices, invoke=OpenFolder(), draw=_set_controls, icon="EXPORT")
def export_material_textures(call: Call[SetChoices]) -> Generator[float, None, Outcome[OperatorResult]]:
    """Writes the requested packed files and their MaterialX network."""
    form, folder, unit = call.properties, call.paths[0], length_scale(call.context.scene)
    profile, texels = TextureProfile.named()[form.profile], form.texels

    def finished(paths: Iterable[Path], losses: Iterable[Fault], unread: tuple[str, ...] = (), /) -> OperatorResult:
        wrote = Finished.wrote(paths)
        kept = tuple(("WARNING", f"A repeating set has no mesh to read {name} from, so what follows it keeps its own value") for name in unread)
        return msgspec.structs.replace(wrote, reports=(*wrote.reports, *kept), skipped=tuple(losses))

    def repeating(held: tuple[MaterialDesign, MaterialLibrary], /) -> Generator[float, None, Outcome[OperatorResult]]:
        design, library = held
        stem, unread = bpy.path.clean_name(design.material.name), design.required.map(lambda tree: tuple(sorted(tree.attributes))).default_value(())

        def packed(path: Path, /) -> Generator[float, None, Outcome[Delivery]]:
            return (yield from continued(MaterialFile.read(path), lambda file: profile.write(file, folder, stem)))

        def formed(raster: Raster, /) -> Generator[float, None, Outcome[Delivery]]:
            channels = profile.sources(raster.listing)
            with TemporaryDirectory(dir=folder, prefix=".", ignore_cleanup_errors=True) as scratch:
                whole = MaterialMaps.stream(Path(scratch) / f"{stem}{_EXR}", raster.shape, lambda window: raster.reading(channels, window=window), repeats=raster.repeats)
                return (yield from chained(whole, packed, share=0.8))

        delivery = yield from continued(design.tile(library, unit, texels=texels), formed)
        return delivery.map(lambda written: finished(written.paths, written.losses, unread))

    def worn(whole: ObjectBake, /) -> Generator[float, None, Outcome[OperatorResult]]:
        bake = whole.delivered
        stem, lost = bpy.path.clean_name(bake.unwrapped.receiver.name), bake.losses

        def packed(files: dict[int, MaterialFile], /) -> Generator[float, None, Outcome[OperatorResult]]:
            delivered = list[Outcome[Delivery]]()
            for index, (tile, file) in enumerate(files.items()):
                delivered.append((yield from portion(profile.write(file, folder, stem if len(files) == 1 else f"{stem}.{tile}"), start=index / len(files), share=1.0 / len(files))))
            return completed(delivered).map(lambda held: finished((path for one in held for path in one.paths), (*lost, *(loss for one in held for loss in one.losses))))

        with TemporaryDirectory(dir=folder, prefix=".", ignore_cleanup_errors=True) as scratch:
            return (yield from chained(bake.write(Path(scratch), name=stem), packed, share=0.8))

    if form.use_object:
        return (yield from continued(active_item(call.context).bind(partial(_read, call.addon)), worn))
    return (yield from continued(combined(MaterialDesign.active(call.context), LIBRARY[call.addon]()).outcome, repeating))


@Operator.of(condition=ACTIVE_OBJECT, invoke=SaveFile(extensions=(_EXR,)), icon="EXPORT")
def export_material_atlas(call: Call) -> Generator[float, None, Outcome[OperatorResult]]:
    """Writes everything the active object wears as full-precision material properties, one file for each UDIM tile."""
    path = call.paths[0]

    def written(whole: ObjectBake, /) -> Generator[float, None, Outcome[OperatorResult]]:
        bake = whole.delivered
        files = yield from bake.write(path.parent, name=path.stem)
        return files.map(lambda held: msgspec.structs.replace(Finished.wrote(file.file.path for file in held.values()), skipped=bake.losses))

    return (yield from continued(active_item(call.context).bind(partial(_read, call.addon)), written))


@Operator.of(ReceivingMap, condition=ACTIVE_OBJECT, invoke=OpenFiles[ReceivingMap](extensions=(_EXR,)), draw=lambda layout, context, form, _addon: receiving_maps(layout, context, form), icon="IMPORT")
def import_material_atlas(call: Call[ReceivingMap]) -> Generator[float, None, Outcome[OperatorResult]]:
    """Shows EXR material planes on the active object, on their recorded UV map or the selected one. Tiles of one set show together."""
    paths, uv_map = call.paths, call.properties.uv_map
    tiled = {int(found["tile"]): (path, found["stem"]) for path in paths if (found := _TILED.fullmatch(path.stem)) is not None}
    name = next(stem for _, stem in tiled.values()) if len(tiled) == len(paths) else paths[0].stem
    tiles = keyed((tile, MaterialFile.read(path)) for tile, (path, _) in tiled.items())
    files: Outcome[MaterialMaps | dict[int, MaterialFile]] = tiles if len(tiled) == len(paths) else MaterialFile.read(paths[0]).bind(MaterialFile.maps)

    def installed(held: tuple[bpy.types.Object, MaterialMaps | dict[int, MaterialFile]], /) -> Generator[float, None, Outcome[OperatorResult]]:
        item, maps = held
        return (yield from install_maps(bpy.context, maps, item, name=name, into=name, uv_map=uv_map, namespace=NAMESPACE)).map(_shown)

    return (yield from continued(combined(active_item(call.context), files).outcome, installed))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
