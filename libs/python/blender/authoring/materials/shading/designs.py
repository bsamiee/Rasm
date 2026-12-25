"""Material designs held as text on Blender materials, with controls drawn from the shader listing."""

from collections.abc import Callable, Iterable, Mapping
from enum import auto, Enum
from functools import cache, partial, reduce
from itertools import groupby
from math import floor, log10
from pathlib import Path
import re
from typing import Annotated, Final, TYPE_CHECKING

import bpy
from expression import Error, Nothing, Ok, Option, option, Some
from expression.collections import seq
from idprop.types import IDPropertyUIManager
import msgspec
import numpy

from rasm.addons.commands.calls import Call
from rasm.addons.commands.dialogs import Popup
from rasm.addons.commands.file_browser import Folder, Open, Save
from rasm.addons.commands.operators import Command, Empty, Operator
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Answer, Done
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import acquired_rows, Acquisitions
from rasm.datablocks.ids.blocks import kept_block
from rasm.datablocks.rna.conditions import Present
from rasm.datablocks.rna.enums import choices, enum_choices, EnumItem
from rasm.datablocks.rna.paths import Struct
from rasm.datablocks.rna.units import length_scale
from rasm.datablocks.snapshots.storage import Stored
from rasm.editors.layout.buttons import operator_button
from rasm.editors.layout.rows import RowDraw
from rasm.materials.baking.surfaces import baked_material
from rasm.materials.shading.commands import ACTIVE
from rasm.records.faults import Fault, joined, Outcome, Reason
from rasm.records.fields import label
from rasm.textures.materials.library import Design, MaterialLibrary, TILE_TEXELS
from rasm.textures.materials.listing import Cavity, Control, Curvature, Image, Listing, Noise, packaged_listing, Property, Role, Varying
from rasm.textures.materials.sets import exported, profiles, properties

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

_SUFFIX: Final = ".json"
_FORM: Final = re.compile(r"\d+\..+")
_LISTED: Final = re.compile(r"(?P<chain>\w+)\[(?P<index>\d+)\]")
_MOST: Final = numpy.iinfo(numpy.int32).max
_SUBTYPES: Final[Mapping[str, "rna_enums.PropertySubtypeItems"]] = {"m": "DISTANCE", "rad": "ANGLE", "K": "TEMPERATURE", "s": "TIME_ABSOLUTE"}

# --- [TYPES] ----------------------------------------------------------------------------


class HeldDesign(msgspec.Struct, frozen=True, kw_only=True):
    """Document of a material with the folder of its images, the place it is seen at in meters, and the place, stage and preset of each step."""

    text: str
    folder: str = ""
    origin: tuple[float, float, float] = (0.0, 0.0, 0.0)
    steps: tuple[tuple[str, str, str | None], ...] = ()


class Found(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Opened design of the active material and the place it is seen at."""

    material: bpy.types.Material
    design: Design
    origin: tuple[float, float, float]


class StageChoice(bpy.types.PropertyGroup):
    """Stage and preset an operator adds."""

    stage: Annotated[str, bpy.props.EnumProperty(name="Stage", items=lambda _owner, _context: _presets())]


class StagePlace(bpy.types.PropertyGroup):
    """Step of a design an operator acts on."""

    place: Annotated[str, bpy.props.StringProperty(name="Place", options={"HIDDEN"})]


class BakeChoices(bpy.types.PropertyGroup):
    """Size and reach of a bake."""

    texels: Annotated[int, bpy.props.IntProperty(name="Texels", description="Side of the baked images", min=16, soft_min=256, soft_max=8192, max=16384, default=TILE_TEXELS)]
    use_surroundings: Annotated[bool, bpy.props.BoolProperty(name="Surroundings", description="Let wear follow the object's own form and the scene around it")]
    surroundings: Annotated[
        float, bpy.props.FloatProperty(name="Reach", description="Distance within which the object and the scene hide the sky", min=0.001, soft_max=2.0, default=0.25, subtype="DISTANCE")
    ]
    another: Annotated[bool, bpy.props.BoolProperty(name="Another Place", description="Show the next part of the material's endless surface", options={"SKIP_SAVE"})]
    subdivided: Annotated[bool, bpy.props.BoolProperty(name="Displaced Mesh", description="Dice the object to two texels when it renders, so relief shows in its outline")]


class FieldKind(Enum):
    """What a control can follow over a surface."""

    NOISE = auto()
    CAVITY = auto()
    CREST = auto()
    HOLLOW = auto()
    PROPERTY = auto()
    IMAGE = auto()

    def field(self, form: "FieldChoices", size: float, /) -> Image | Noise | Property | Cavity | Curvature:
        """Builds the field a form describes, `size` its length in meters."""
        match self:
            case FieldKind.NOISE:
                return Noise(size)
            case FieldKind.CAVITY:
                return Cavity(size)
            case FieldKind.CREST:
                return Curvature(size, 0.0, 1.0 / size)
            case FieldKind.HOLLOW:
                return Curvature(size, 0.0, -1.0 / size, lane=1)
            case FieldKind.PROPERTY:
                return Property(form.property)
            case FieldKind.IMAGE:
                return Image(numpy.empty((1, 1, 1), numpy.float32), path=bpy.path.abspath(form.image), scale=size)


class FieldChoices(bpy.types.PropertyGroup):
    """Field a control follows, between the values it takes at the ends of the field."""

    place: Annotated[str, bpy.props.StringProperty(name="Place", options={"HIDDEN"})]
    kind: Annotated[str, bpy.props.EnumProperty(name="Follows", items=enum_choices(FieldKind))]
    least: Annotated[float, bpy.props.FloatProperty(name="From", description="Value where the field is lowest, in the unit of the listing", precision=4)]
    most: Annotated[float, bpy.props.FloatProperty(name="To", description="Value where the field is highest, in the unit of the listing", precision=4)]
    size: Annotated[
        float, bpy.props.FloatProperty(name="Size", description="Width of the features, the reach of a cavity, or the width an image spans", min=1e-5, soft_max=1.0, default=0.05, subtype="DISTANCE")
    ]
    property: Annotated[str, bpy.props.EnumProperty(name="Property", description="Property of the surface below the stage", items=lambda _owner, _context: _properties())]
    image: Annotated[str, bpy.props.StringProperty(name="Image", subtype="FILE_PATH", options={"PATH_SUPPORTS_BLEND_RELATIVE"})]


class SetChoices(bpy.types.PropertyGroup):
    """Program and size of an exported texture set."""

    profile: Annotated[str, bpy.props.EnumProperty(name="Files for", items=choices((name, label(name), "") for name in profiles()))]
    texels: Annotated[int, bpy.props.IntProperty(name="Texels", description="Side of the images", min=16, soft_min=256, soft_max=8192, max=16384, default=TILE_TEXELS)]


class DesignRows(msgspec.Struct, frozen=True):
    """Controls of the active material's design, one section for each stage and each record inside it."""

    @staticmethod
    def acquisitions(_identity: Identity, /) -> Acquisitions:
        """Returns the commands the rows press."""
        return acquired_rows((
            add_material_stage,
            remove_material_stage,
            open_material_design,
            save_material_design,
            bake_material_design,
            export_material_textures,
            vary_material_control,
            settle_material_control,
        ))

    @staticmethod
    def drawn(identity: Identity, /) -> Outcome[RowDraw]:
        """Binds the rows to the extension that owns the designs."""
        return Ok(partial(_sections, identity))


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(StageChoice, condition=Some(Present(descriptor=ACTIVE)), invoke=Some(Popup.search()), icon=Some("ADD"))
def add_material_stage(call: Call[StageChoice]) -> Outcome[Answer]:
    """Adds a stage to the design of the active material, or starts one on the active object."""
    stage, _, preset = call.properties.stage.partition(".")

    def started(library: MaterialLibrary, /) -> Outcome[None]:
        def filled(made: bpy.types.Material, /) -> Outcome[None]:
            return library.design(library.material(stage, preset)).bind(lambda design: _held(call, made, design)).map(lambda _: setattr(call.context.active_object, "active_material", made))

        return kept_block(Ok(bpy.data.materials.new(label(stage))), filled)

    def joined_on(found: Found, /) -> Outcome[None]:
        chain = "weathered" if found.design.library.listing.stages[stage].role is Role.WEAR else "formed"
        return found.design.edited(chain, [*_chained(found.design, chain), {"stage": stage, "base": preset}]).bind(partial(_held, call, found.material, origin=found.origin))

    return (_library(call.identity.package).bind(started) if _stated(call.identity, call.context).is_none() else _found(call).bind(joined_on)).map(lambda _: Done())


@Operator.of(StagePlace, icon=Some("X"))
def remove_material_stage(call: Call[StagePlace]) -> Outcome[Answer]:
    """Removes a stage from the design of the active material."""

    def removed(found: Found, /) -> Outcome[None]:
        place = _LISTED.fullmatch(call.properties.place)
        if place is None:
            return Error(Fault.of(Reason.OUTSIDE, call.properties.place, member="a stage of the finished surface"))
        kept = [stage for index, stage in enumerate(_chained(found.design, place["chain"])) if index != int(place["index"])]
        return found.design.edited(place["chain"], kept or None).bind(partial(_held, call, found.material, origin=found.origin))

    return _found(call).bind(removed).map(lambda _: Done())


@Operator.of(Empty, condition=Some(Present(descriptor=ACTIVE)), invoke=Some(Open[Empty](extensions=lambda _: (_SUFFIX,))), icon=Some("FILE_FOLDER"))
def open_material_design(call: Call[Empty]) -> Outcome[Answer]:
    """Opens a design file on the active object as a new material."""
    path = call.paths[0]

    def opened(design: Design, /) -> Outcome[None]:
        return kept_block(Ok(bpy.data.materials.new(label(path.stem))), lambda made: _held(call, made, design).map(lambda _: setattr(call.context.active_object, "active_material", made)))

    return _library(call.identity.package).bind(lambda library: library.design(path)).bind(opened).map(lambda _: Done())


@Operator.of(Empty, invoke=Some(Save[Empty](extensions=lambda _: (_SUFFIX,))), icon=Some("FILE_TICK"))
def save_material_design(call: Call[Empty]) -> Outcome[Answer]:
    """Writes the design of the active material to a file that states every value."""
    return _found(call).bind(lambda found: found.design.written(call.paths[0])).map(lambda path: Done.wrote((path,)))


@Operator.of(BakeChoices, condition=Some(Present(descriptor=ACTIVE)), invoke=Some(Popup.dialog()), icon=Some("RENDER_STILL"))
def bake_material_design(call: Call[BakeChoices]) -> Outcome[Answer]:
    """Bakes the design of the active material over the active object, with the controls as they stand."""
    form, item, unit = call.properties, call.context.active_object, _unit(call.context)

    def baked(found: Found, /) -> Outcome[None]:
        origin = (found.origin[0] + found.design.substance.width * form.another, *found.origin[1:])
        return baked_material(
            call.context,
            found.design,
            item,
            into=found.material,
            texels=form.texels,
            surroundings=form.surroundings * unit if form.use_surroundings else None,
            subdivided=form.subdivided,
            namespace=call.identity.manifest.id,
            origin=origin,
        ).bind(lambda _: _held(call, found.material, found.design, origin=origin))

    return _found(call).bind(baked).map(lambda _: Done())


@Operator.of(SetChoices, invoke=Some(Folder()), icon=Some("EXPORT"))
def export_material_textures(call: Call[SetChoices]) -> Outcome[Answer]:
    """Bakes a repeating tile of the active material's design into the image files another program expects."""
    form = call.properties

    def written(found: Found, /) -> Outcome[tuple[Path, ...]]:
        maps = found.design.library.bake(found.design, texels=form.texels, origin=found.origin, channels=properties(form.profile))
        return maps.bind(lambda baked: exported(baked, call.paths[0], bpy.path.clean_name(found.material.name), form.profile))

    return _found(call).bind(written).map(Done.wrote)


def _field_controls(layout: bpy.types.UILayout, _context: bpy.types.Context, form: FieldChoices, _identity: Identity, /) -> None:
    layout.use_property_split = True
    shown = {FieldKind.PROPERTY: ("property",), FieldKind.IMAGE: ("image", "size")}.get(FieldKind[form.kind], ("size",))
    seq.iter(partial(layout.prop, form))(("kind", *shown, "least", "most"))


@Operator.of(FieldChoices, invoke=Some(Popup.dialog()), draw=Some(_field_controls), icon=Some("TEXTURE"))
def vary_material_control(call: Call[FieldChoices]) -> Outcome[Answer]:
    """Lets a control follow a field over the surface, as dust gathers in cavities or wear shows on crests."""
    form = call.properties
    varying = Varying(form.least, form.most, FieldKind[form.kind].field(form, form.size * _unit(call.context)))
    return _changed(call, form.place, lambda design: varying.document(design.library.listing))


@Operator.of(StagePlace, icon=Some("X"))
def settle_material_control(call: Call[StagePlace]) -> Outcome[Answer]:
    """Returns a control to the value of its preset."""
    return _changed(call, call.properties.place, lambda _: None)


def _changed[T: bpy.types.PropertyGroup](call: Call[T], place: str, value: Callable[[Design], object], /) -> Outcome[Answer]:
    return _found(call).bind(lambda found: found.design.edited(place, value(found.design)).bind(partial(_held, call, found.material, origin=found.origin))).map(lambda _: Done())


# --- [STATE]


@cache
def _library(package: str, /) -> Outcome[MaterialLibrary]:
    """Opens the packaged library once for the session, its compiled pipelines kept in the user folder of the extension."""
    return MaterialLibrary.open(archives=Path(bpy.utils.extension_path_user(package, path="material_pipelines", create=True)))


def _store(identity: Identity, /) -> Stored[HeldDesign]:
    return Stored.keyed(identity.manifest.id, "design", msgspec.msgpack.Decoder(HeldDesign))


def _stated(identity: Identity, context: bpy.types.Context, /) -> Option[tuple[bpy.types.Material, HeldDesign]]:
    material = option.of_optional(context.active_object).bind(lambda item: option.of_optional(item.active_material))
    return material.bind(lambda made: _store(identity).read(made).to_option().bind(lambda held: held.map(lambda design: (made, design))))


def _unit(context: bpy.types.Context, /) -> float:
    return length_scale(context.scene.unit_settings) if context.scene is not None else 1.0


def _found[T: bpy.types.PropertyGroup](call: Call[T], /) -> Outcome[Found]:
    """Opens the design of the active material with every control its form changed."""
    unit = _unit(call.context)

    def opened(library: MaterialLibrary, stated: tuple[bpy.types.Material, HeldDesign], /) -> Outcome[Found]:
        material, held = stated

        def edited(design: Design, /) -> Outcome[Design]:
            changes = (
                (f"{step.place}.{control.path}", _document(live, control, unit))
                for index, step in enumerate(design.steps)
                for control in step.stage.controls
                if control.path not in step.varying
                if (live := material.get(f"{index}.{control.path}")) is not None and not numpy.allclose(live, _native(step.values[control.path], control, unit), rtol=1e-6, atol=0.0)
            )
            return reduce(lambda whole, change: whole.bind(lambda known: known.edited(*change)), changes, Ok(design))

        return library.design(held.text, folder=Path(held.folder)).bind(edited).map(lambda design: Found(material=material, design=design, origin=held.origin))

    return joined(opened, _library(call.identity.package), _stated(call.identity, call.context).to_result_with(lambda: Fault.of(Reason.ABSENT, call.context, member="material design")))


def _held[T: bpy.types.PropertyGroup](call: Call[T], material: bpy.types.Material, design: Design, /, *, origin: tuple[float, float, float] = (0.0, 0.0, 0.0)) -> Outcome[None]:
    """Stores a design on its material and states every fixed control as a property with its limits, unit and meaning."""
    unit = _unit(call.context)
    seq.iter(material.pop)(tuple(filter(lambda key: _FORM.fullmatch(key) is not None, material.id_properties_ensure().keys())))
    for index, step in enumerate(design.steps):
        base = step.stage.bases[step.base].values if step.base is not None else {}
        for control in step.stage.controls:
            if control.path not in step.varying:
                key, usual = f"{index}.{control.path}", base.get(control.path, step.values[control.path])
                material[key] = _native(step.values[control.path], control, unit)
                seq.iter(partial(_describe, control, _native(usual, control, unit), unit))(option.of_optional(material.id_properties_ui(key)).to_list())
    steps = tuple((step.place, step.stage.name, step.base) for step in design.steps)
    return _store(call.identity).write(material, HeldDesign(text=design.text, folder=str(design.folder), origin=origin, steps=steps))


def _chained(design: Design, chain: str, /) -> list[object]:
    document: Mapping[str, list[object]] = msgspec.json.decode(design.text)
    return document.get(chain, [])


# --- [CONTROLS]


@cache
def _properties() -> tuple[EnumItem, ...]:
    listed = packaged_listing().map(lambda listing: listing.stored).default_value({})
    return choices((name, label(name), channel.meaning) for name, channel in listed.items() if channel.lanes == 1)


@cache
def _presets() -> tuple[EnumItem, ...]:
    """Lists every preset of the stages that take one surface, none where no library is packaged."""
    listed = packaged_listing().map(lambda listing: listing.stages).default_value({})
    return choices(
        (f"{name}.{preset}", f"{label(name)}, {label(preset)}", label(stage.role))
        for name, stage in sorted(listed.items(), key=lambda row: (row[1].role, row[0]))
        if stage.surfaces == 1
        for preset in stage.bases
    )


def _native(lanes: Iterable[float], control: Control, unit: float, /) -> float | tuple[float, ...]:
    """Returns the lanes of a control in scene units, whole numbers within those a property holds."""
    numbers = tuple(_lane(control, unit, lane) for lane in lanes)
    return numbers if control.lanes > 1 else numbers[0]


def _lane(control: Control, unit: float, value: float, /) -> float:
    return min(int(value), _MOST) if numpy.dtype(control.scalar).kind != "f" else control.number(value) / (unit if control.code == "m" else 1.0)


def _document(live: object, control: Control, unit: float, /) -> object:
    return (numpy.asarray(live) * unit).tolist() if control.code == "m" else numpy.asarray(live).tolist()


def _describe(control: Control, usual: float | tuple[float, ...], unit: float, shown: IDPropertyUIManager, /) -> None:
    if control.cases:
        shown.update(items=[(case.name, label(case.name), "", "NONE", case.value) for case in control.cases], default=usual, description=control.meaning)
    else:
        least, most, soft_least, soft_most = (None if bound is None else _lane(control, unit, bound) for bound in (control.least, control.most, control.usual_least, control.usual_most))
        subtype = "COLOR" if control.color else _SUBTYPES.get(control.code, "NONE")
        shown.update(min=least, max=most, soft_min=soft_least, soft_max=soft_most, subtype=subtype, default=usual, description=control.meaning)
        if numpy.dtype(control.scalar).kind == "f":
            stated = numpy.abs(numpy.atleast_1d(usual))
            shown.update(precision=min(numpy.finfo(numpy.float32).precision, max(3, 2 - floor(log10(numpy.min(stated, initial=1.0, where=stated > 0.0))))))


def _sections(identity: Identity, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context, /) -> None:

    def press(under: bpy.types.UILayout, command: Command, title: str = "", /, **values: str | bool | float) -> None:
        identity.telemetry.faulted(operator_button(under, identity, Placement(command, values), {"text": title, "icon": command.icon.default_value("NONE")}))

    def control_row(material: bpy.types.Material, index: int, place: str, under: bpy.types.UILayout, title: str, control: Control, /) -> None:
        key, row = f"{index}.{control.path}", under.row(align=True)
        if key not in material:
            row.label(text=f"{title} varies", translate=False)
            press(row, settle_material_control, place=f"{place}.{control.path}")
            return
        row.prop(material, f'["{key}"]', text=title, translate=False)
        if control.lanes == 1 and not control.cases and control.scalar in {"float32", "uint32", "int32"}:
            value = float(material[key]) * (_unit(context) if control.code == "m" else 1.0)
            least, most = (value * share if usual is None else usual for usual, share in ((control.usual_least, 0.5), (control.usual_most, 1.5)))
            press(row, vary_material_control, place=f"{place}.{control.path}", least=least, most=most)

    press(layout, add_material_stage, "Add Material Stage")
    press(layout, open_material_design, "Open Material Design")

    def shown(listing: Listing, material: bpy.types.Material, held: HeldDesign, /) -> None:
        stages = {stage.name: stage for stage in listing.formations}
        for index, (place, name, base) in enumerate(held.steps):
            header, body = layout.panel(f"{identity.manifest.id}_design_{index}", default_closed=index > 0)
            title = label(name.partition("_")[2])
            header.label(text=title if base is None else f"{title}, {label(base)}", translate=False)
            if _LISTED.fullmatch(place):
                press(header, remove_material_stage, place=place)
            if body is not None:
                _controls(body, partial(control_row, material, index, place), f"{index}", tuple((control.steps, control) for control in stages[name].controls))
        press(layout, bake_material_design, "Bake Material")
        press(layout, bake_material_design, "Another Place", another=True)
        press(layout, export_material_textures, "Export Texture Set")
        press(layout, save_material_design, "Save Material Design")

    match packaged_listing(), _stated(identity, context):
        case Ok(listing), Some((material, held)):
            shown(listing, material, held)
        case Error(faults), _:
            layout.label_multiline(text=faults[0].message)
        case Ok(), Nothing():
            pass


def _controls(layout: bpy.types.UILayout, row: Callable[[bpy.types.UILayout, str, Control], None], place: str, rows: tuple[tuple[tuple[str | int, ...], Control], ...], /) -> None:
    """Draws the controls of one record in the order of the record, those inside another under its name."""
    layout.use_property_split = True
    for name, group in groupby(rows, key=lambda held: held[0][0]):
        title, within = label(name) if isinstance(name, str) else str(name + 1), tuple((steps[1:], control) for steps, control in group)
        match within:
            case (((), control),):
                row(layout, title, control)
            case _:
                header, body = layout.panel(f"{place}.{name}", default_closed=True)
                header.label(text=title, translate=False)
                if body is not None:
                    _controls(body, row, f"{place}.{name}", within)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "DesignRows",
    "HeldDesign",
    "add_material_stage",
    "bake_material_design",
    "export_material_textures",
    "open_material_design",
    "remove_material_stage",
    "save_material_design",
    "settle_material_control",
    "vary_material_control",
]
