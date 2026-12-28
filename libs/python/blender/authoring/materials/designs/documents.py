"""Material designs stored on Blender materials, with controls drawn from the shader listing."""

from collections import Counter
from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager, ExitStack
from functools import cache, lru_cache, partial
from itertools import groupby
from math import floor, log10
from pathlib import Path
from typing import Annotated, Final, Literal, Self, TYPE_CHECKING, Unpack

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from idprop.types import IDPropertyUIManager
from mathutils import Euler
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
from rasm.addons.registration.forms import Callbacks
from rasm.addons.registration.resources import Resource
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.operators import OperatorValue
from rasm.datablocks.rna.enums import enum_items, EnumItem
from rasm.datablocks.rna.structs import BpyStruct, PropertyCollection
from rasm.datablocks.rna.units import length_scale
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.editors.layout.buttons import operator_button
from rasm.editors.layout.rows import RowDraw
from rasm.materials.baking.positions import SurfaceSpace
from rasm.materials.baking.surfaces import Atlas, MappedMaterial
from rasm.materials.slots import ACTIVE_OBJECT, assign_material
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.names import label
from rasm.records.structs import Case, case_types
from rasm.records.transactions import commit
from rasm.textures.materials.library import Design, MaterialBake, MaterialLibrary, TILE_TEXELS
from rasm.textures.materials.listing import Cavity, Control, Curvature, FieldSpace, IdentityField, Image, Noise, packaged_listing, Property, Role, Stage, Variation, Varying
from rasm.textures.materials.sets import profiles

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

_SUFFIX: Final = ".json"
_EXR: Final = ".exr"
_FIELDS: Final = case_types(Variation)
_SUBTYPES: Final[Mapping[str, "rna_enums.PropertySubtypeItems"]] = {"m": "DISTANCE", "rad": "ANGLE", "K": "TEMPERATURE", "s": "TIME_ABSOLUTE"}

# --- [TYPES] ----------------------------------------------------------------------------


class _DesignSettings(msgspec.Struct, frozen=True, kw_only=True):
    """Native material document, source folder and placement in meters."""

    text: str
    folder: str = ""
    origin: tuple[float, float, float] = (0.0, 0.0, 0.0)
    atlas: Atlas = msgspec.field(default_factory=Atlas)
    rotation: tuple[float, float, float] = (0.0, 0.0, 0.0)
    units: float = 1.0

    def bake(self, context: bpy.types.Context, design: Design, /, *, tile: int | None = None, draft: bool = False, **options: Unpack[MaterialBake]) -> Outcome[MappedMaterial]:
        """Applies the saved placement to an object bake or a periodic tile at the requested resolution."""
        atlas = self.atlas if tile is None else Atlas(texels=tile)
        rotation = Euler(self.rotation).to_quaternion()
        placed: MaterialBake = {**options, "origin": self.origin, "turn": (rotation.x, rotation.y, rotation.z, rotation.w)}
        return (atlas.draft if draft else atlas).bake(context, design, context.active_object if tile is None else None, **placed)


class _DesignSession(msgspec.Struct, frozen=True, eq=False):
    """The lazy shader library and last opened document of one enabled extension."""

    library: Callable[[], Outcome[MaterialLibrary]]
    design: Callable[[str, str], Outcome[Design]]

    @classmethod
    @contextmanager
    def held(cls, identity: Identity, /) -> Generator[Self]:
        """Reuses the library and last document across redraws until the extension is disabled."""

        @cache
        def library() -> Outcome[MaterialLibrary]:
            return MaterialLibrary.open(archives=Path(bpy.utils.extension_path_user(identity.package, path="material_pipelines", create=True)))

        @lru_cache(maxsize=1)
        def design(text: str, folder: str, /) -> Outcome[Design]:
            return library().bind(lambda source: source.design(text, folder=Path(folder)))

        try:
            yield cls(library, design)
        finally:
            design.cache_clear()
            library.cache_clear()
            _presets.cache_clear()
            _properties.cache_clear()
            packaged_listing.cache_clear()


class _ActiveDesign(msgspec.Struct, frozen=True, eq=False):
    """Opened design of the active material and the place it is seen at."""

    material: bpy.types.Material
    design: Design
    settings: _DesignSettings

    def changed[T: bpy.types.PropertyGroup](self, call: Call[T], edit: Callable[[Design], Outcome[Design]], /) -> Outcome[None]:
        """Carries the current placement to the edited document on the active material."""
        return edit(self.design).bind(partial(_store_design, call, self.material, previous=self.settings))


class StageChoice(bpy.types.PropertyGroup):
    """Stage, preset and surfaces that feed an operation in a design."""

    place: Annotated[str, bpy.props.StringProperty(name="Place", options={"HIDDEN", "SKIP_SAVE"})]
    editing: Annotated[bool, bpy.props.BoolProperty(name="Edit", options={"HIDDEN", "SKIP_SAVE"})]
    result: Annotated[str, bpy.props.StringProperty(name="Name", description="Name the result for later stages", options={"SKIP_SAVE"})]
    stage: Annotated[str, bpy.props.StringProperty(name="Stage", search=lambda _owner, _context, _text: _presets())]
    on: Annotated[str, bpy.props.StringProperty(name="On", description="Earlier named result, or leave blank to use the preceding stage", options={"SKIP_SAVE"})]
    second: Annotated[str, bpy.props.StringProperty(name="With", description="Name of the second surface already in the design", options={"SKIP_SAVE"})]
    second_preset: Annotated[str, bpy.props.StringProperty(name="Build Second Surface", search=lambda _owner, _context, _text: _presets(single=True), options={"SKIP_SAVE"})]

    @staticmethod
    def destination(form: "StageChoice", stage: Stage | None, /) -> str:
        """An explicit position takes precedence over the stage's usual chain."""
        return form.place or ("weathered" if stage is not None and stage.role is Role.WEAR else "formed")


class StagePlace(bpy.types.PropertyGroup):
    """Step of a design an operator acts on."""

    place: Annotated[str, bpy.props.StringProperty(name="Place", options={"HIDDEN"})]
    direction: Annotated[int, bpy.props.IntProperty(name="Direction", min=-1, max=1, options={"HIDDEN"})]


class Chart(bpy.types.PropertyGroup):
    """The receiving UV layer on the evaluated mesh."""

    uv_map: Annotated[str, bpy.props.StringProperty(name="UV Map", description="Blank uses the stored layer or the active UV map", options={"SKIP_SAVE"})]

    @staticmethod
    def draw(layout: bpy.types.UILayout, context: bpy.types.Context, form: "Chart", _identity: Identity, /) -> None:
        """Offers UV layers including any generated by modifiers."""
        item = context.active_object
        data = item.evaluated_get(context.evaluated_depsgraph_get()).data if item is not None else None
        if isinstance(data, bpy.types.Mesh):
            layout.prop_search(form, "uv_map", data, "uv_layers")


class BakeChoices(Chart):
    """Size and reach of a bake."""

    texels: Annotated[int, bpy.props.IntProperty(name="Columns", min=16, soft_min=256, soft_max=8192, max=16384, default=TILE_TEXELS)]
    rows: Annotated[int, bpy.props.IntProperty(name="Rows", description="Zero uses the number of columns", min=0, soft_max=8192, max=16384)]
    space: Annotated[str, bpy.props.EnumProperty(name="Coordinates", items=enum_items(SurfaceSpace), default=SurfaceSpace.OBJECT.name)]
    origin: Annotated[tuple[float, float, float], bpy.props.FloatVectorProperty(name="Origin", subtype="TRANSLATION", size=3)]
    rotation: Annotated[Euler, bpy.props.FloatVectorProperty(name="Rotation", subtype="EULER", size=3)]
    pitch: Annotated[float, bpy.props.FloatProperty(name="Pitch", description="Distance per texel, zero measures it from the UV map", min=0.0, subtype="DISTANCE", precision=6)]
    padding: Annotated[int, bpy.props.IntProperty(name="Gutter", description="Texels extended past chart edges", min=0, default=Atlas().padding)]
    use_surroundings: Annotated[bool, bpy.props.BoolProperty(name="Surroundings", description="Let wear follow the object's own form and the scene around it")]
    surroundings: Annotated[
        float, bpy.props.FloatProperty(name="Reach", description="Distance within which the object and the scene hide the sky", min=0.001, soft_max=2.0, default=0.25, subtype="DISTANCE")
    ]
    advance: Annotated[bool, bpy.props.BoolProperty(name="Next Sample", description="Shift the origin by one material width", options={"SKIP_SAVE"})]
    preview: Annotated[bool, bpy.props.BoolProperty(name="Draft", description="Bake one quarter of the selected rows and columns", options={"SKIP_SAVE"})]
    subdivided: Annotated[bool, bpy.props.BoolProperty(name="Displaced Mesh", description="Dice the object to two texels when it renders, so relief shows in its outline")]


class Knot(bpy.types.PropertyGroup):
    """One control point of a field response, including coincident points at a step."""

    enabled: Annotated[bool, bpy.props.BoolProperty(name="Include")]
    share: Annotated[float, bpy.props.FloatProperty(name="Input", subtype="FACTOR", min=0.0, max=1.0)]
    taken: Annotated[float, bpy.props.FloatProperty(name="Output", subtype="FACTOR", min=0.0, max=1.0)]


class _FieldSource(msgspec.Struct, frozen=True, kw_only=True):
    """Local or shared field as written by the native encoder, which omits zero values."""

    kind: str = str(Noise.__struct_config__.tag)
    lane: int | Literal["each", "luminance"] = 0
    space: FieldSpace = FieldSpace.AUTOMATIC
    image: str = ""
    property: str = ""
    scale: float = 0.0
    radius: float = 0.0
    offset: tuple[float, float, float] = (0.0, 0.0, 0.0)
    seed: int = 0
    octaves: int = Noise(1.0).octaves
    least: float = 0.0
    most: float = 0.0
    curve: tuple[tuple[float, float], ...] = ()


class _FieldRange(msgspec.Struct, frozen=True):
    """Control bounds and either a local field or a reference with an optional channel override."""

    field: _FieldSource | str
    least: float | tuple[float, ...]
    most: float | tuple[float, ...]
    lane: int | None = None


class FieldChoices(bpy.types.PropertyGroup):
    """Field a control follows, between the values it takes at the ends of the field."""

    place: Annotated[str, bpy.props.StringProperty(name="Place", options={"HIDDEN"})]
    kind: Annotated[str, bpy.props.EnumProperty(name="Follows", items=enum_items(Variation))]
    reference: Annotated[str, bpy.props.StringProperty(name="Shared Field", description="Name an existing field to reuse it, or give this field a name to share it")]
    replace: Annotated[bool, bpy.props.BoolProperty(name="Replace Shared Field", description="Use the settings below for every control that shares this field", options={"SKIP_SAVE"})]
    override_lane: Annotated[int, bpy.props.IntProperty(name="Shared Channel", description="Use the field's own channel at -1", min=-1, max=5, default=-1)]
    lanes: Annotated[int, bpy.props.IntProperty(name="Channels", min=1, max=4, default=1, options={"HIDDEN"})]
    least: Annotated[tuple[float, ...], bpy.props.FloatVectorProperty(name="From", description="Values at the start of the field in the listed unit", size=4, precision=6)]
    most: Annotated[tuple[float, ...], bpy.props.FloatVectorProperty(name="To", description="Values at the end of the field in the listed unit", size=4, precision=6)]
    size: Annotated[
        float, bpy.props.FloatProperty(name="Size", description="Width of the features, the reach of a cavity, or the width an image spans", min=0.0, soft_max=1.0, default=0.05, subtype="DISTANCE")
    ]
    property: Annotated[str, bpy.props.EnumProperty(name="Property", description="Property of the surface below the stage", items=lambda _owner, _context: _properties())]
    identity_property: Annotated[str, bpy.props.EnumProperty(name="Identity", items=enum_items((name, label(name), "") for name in ("element", "part", "constituent", "region")), default="element")]
    seed: Annotated[int, bpy.props.IntProperty(name="Seed", description="Signed representation of the 32-bit field seed")]
    octaves: Annotated[int, bpy.props.IntProperty(name="Octaves", default=Noise(1.0).octaves, min=1)]
    lane: Annotated[
        int, bpy.props.IntProperty(name="Channel", description="Curvature uses 0 for crests and 1 for hollows. Image channels run from 0 to 3, 4 follows each lane and 5 reads luminance", min=0, max=5)
    ]
    offset: Annotated[tuple[float, float, float], bpy.props.FloatVectorProperty(name="Offset", subtype="TRANSLATION", size=3)]
    space: Annotated[str, bpy.props.EnumProperty(name="Coordinates", items=enum_items(FieldSpace), default=FieldSpace.AUTOMATIC.name)]
    use_range: Annotated[bool, bpy.props.BoolProperty(name="Remap Field Range")]
    field_range: Annotated[tuple[float, float], bpy.props.FloatVectorProperty(name="Field Range", size=2, default=(0.0, 1.0))]
    curve: Annotated[PropertyCollection[Knot], bpy.props.CollectionProperty(type=Knot, name="Response Curve", options={"SKIP_SAVE"})]
    image: Annotated[str, bpy.props.StringProperty(name="Image", subtype="FILE_PATH", options={"PATH_SUPPORTS_BLEND_RELATIVE"})]


class SetChoices(bpy.types.PropertyGroup):
    """Program and size of an exported texture set."""

    profile: Annotated[str, bpy.props.EnumProperty(name="Files for", items=enum_items((name, label(name), "") for name in profiles()))]
    texels: Annotated[int, bpy.props.IntProperty(name="Texels", description="Side of the images", min=16, soft_min=256, soft_max=8192, max=16384, default=TILE_TEXELS)]
    object_atlas: Annotated[bool, bpy.props.BoolProperty(name="Object Atlas", description="Use the active object and its saved bake settings")]

    @staticmethod
    def draw(layout: bpy.types.UILayout, _context: bpy.types.Context, form: "SetChoices", _identity: Identity, /) -> None:
        """The object's atlas keeps its own dimensions, while a periodic texture set chooses a tile size."""
        layout.prop(form, "profile")
        layout.prop(form, "object_atlas")
        if not form.object_atlas:
            layout.prop(form, "texels")


class DesignRows(msgspec.Struct, frozen=True):
    """Controls of the active material's design, one section for each stage and each record inside it."""

    @staticmethod
    def acquisitions(_identity: Identity, /) -> Acquisitions:
        """Registers the design session and the commands the rows press."""
        return acquired_rows((
            _DESIGNS,
            material_stage,
            move_material_stage,
            measure_after_stage,
            open_material_design,
            save_material_design,
            bake_material_design,
            export_material_textures,
            export_material_atlas,
            import_material_atlas,
            vary_material_control,
            clear_material_entry,
        ))

    @staticmethod
    def drawn(identity: Identity, /) -> Outcome[RowDraw]:
        """Binds the rows to the extension that owns the designs."""
        return Ok(partial(_sections, identity))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [STAGES]


def _stage_controls(layout: bpy.types.UILayout, _context: bpy.types.Context, form: StageChoice, _identity: Identity, /) -> None:
    layout.use_property_split = True
    if not form.editing:
        layout.prop(form, "stage")
    layout.prop(form, "result")
    layout.prop(form, "on")
    stage = packaged_listing().map(lambda listing: listing.stages.get(form.stage.partition(".")[0])).default_value(None)
    if stage is not None and stage.surfaces == 2:
        layout.prop(form, "second")
        if not form.second:
            layout.prop(form, "second_preset")


def _surfaces(identity: Identity, form: StageChoice, context: bpy.types.Context, _text: str, /) -> Iterable[str]:
    def available(active: _ActiveDesign, /) -> tuple[str, ...]:
        stage = active.design.library.listing.stages.get(form.stage.partition(".")[0])
        return active.design.names_before(StageChoice.destination(form, stage))

    return _active_design(identity, context).default_value(NOTHING).map(available).default_value(())


@Operator.of(
    StageChoice,
    condition=Some(ACTIVE_OBJECT),
    invoke=Some(Popup.dialog()),
    draw=Some(_stage_controls),
    callbacks=Some(lambda identity: {name: Callbacks[StageChoice](search=partial(_surfaces, identity)) for name in ("on", "second")}),
    icon=Some("ADD"),
)
def material_stage(call: Call[StageChoice]) -> Outcome[Answer]:
    """Builds or connects a stage, renaming its result together with the connections that use it."""
    form = call.properties

    def entry(choice: str, /) -> dict[str, str]:
        stage, _, preset = choice.partition(".")
        return {key: value for key, value in (("stage", stage), ("base", preset)) if value}

    def inputs(surfaces: int, /) -> dict[str, object]:
        second = form.second or ([entry(form.second_preset)] if form.second_preset else None)
        return {"name": form.result, "on": form.on, **({"with": second} if surfaces == 2 else {})}

    def connected(design: Design, /) -> Outcome[Design]:
        changes = {
            path: value or None
            for key, value in inputs(design.library.listing.stages[form.stage].surfaces).items()
            if (current := design.value(path := f"{form.place}.{key}")) != value and (value or isinstance(current, str))
        }
        return design.edited(changes)

    def added(library: MaterialLibrary, /) -> Outcome[None]:
        stage = library.listing.stages.get(form.stage.partition(".")[0])
        if stage is None:
            return Error(Fault.of(Reason.ABSENT, form.stage, member="catalog stage"))
        recipe = {**entry(form.stage), **{key: value for key, value in inputs(stage.surfaces).items() if value}}

        def joined_on(design: Design, /) -> Outcome[Design]:
            chain = StageChoice.destination(form, stage)
            count = sum(step.position[0] == chain for step in design.steps)
            return design.edited({f"{chain}[{count}]": recipe})

        def started(current: Option[_ActiveDesign], /) -> Outcome[None]:
            if isinstance(current, Some):
                return current.value.changed(call, joined_on)
            text = msgspec.json.encode({"formed": [recipe]}).decode()
            return library.design(text, folder=Path(bpy.path.abspath("//"))).bind(lambda design: _new_material(call, design, label(stage.name)))

        return _active_design(call.identity, call.context, editable=True).bind(started)

    return _changed(call, connected) if form.editing else _DESIGNS[call.identity].library().bind(added).map(lambda _: Done())


@Operator.of(StagePlace, icon=Some("SORTSIZE"))
def move_material_stage(call: Call[StagePlace]) -> Outcome[Answer]:
    """Moves a stage one position in its chain, retaining its named references."""
    return _changed(call, lambda design: design.moved(call.properties.place, call.properties.direction))


@Operator.of(StagePlace, icon=Some("MOD_DISPLACE"))
def measure_after_stage(call: Call[StagePlace]) -> Outcome[Answer]:
    """Measures the formed relief just after this stage, then evaluates the remaining stages above it."""
    return _changed(call, lambda design: design.measured_after(call.properties.place))


@Operator.of(Empty, condition=Some(ACTIVE_OBJECT), invoke=Some(Open[Empty](extensions=lambda _: (_SUFFIX,))), icon=Some("FILE_FOLDER"))
def open_material_design(call: Call[Empty]) -> Outcome[Answer]:
    """Opens a design file on the active object as a new material."""
    path = call.paths[0]
    return _DESIGNS[call.identity].library().bind(lambda library: library.design(path)).bind(lambda design: _new_material(call, design, label(path.stem))).map(lambda _: Done())


@Operator.of(Empty, invoke=Some(Save[Empty](extensions=lambda _: (_SUFFIX,))), icon=Some("FILE_TICK"))
def save_material_design(call: Call[Empty]) -> Outcome[Answer]:
    """Writes the design of the active material to a file that states every value."""
    return _required_design(call).bind(lambda found: found.design.written(call.paths[0])).map(lambda path: Done.wrote((path,)))


# --- [BAKING]


def _bake_controls(layout: bpy.types.UILayout, context: bpy.types.Context, form: BakeChoices, identity: Identity, /) -> None:
    layout.use_property_split = True
    Chart.draw(layout, context, form, identity)
    seq.iter(partial(layout.prop, form))(("space", "origin", "rotation", "texels", "rows", "pitch", "padding", "preview", "subdivided", "use_surroundings"))
    if form.use_surroundings:
        layout.prop(form, "surroundings")


@Operator.of(BakeChoices, condition=Some(ACTIVE_OBJECT), invoke=Some(Popup.dialog()), draw=Some(_bake_controls), icon=Some("RENDER_STILL"))
def bake_material_design(call: Call[BakeChoices]) -> Outcome[Answer]:
    """Bakes the design of the active material over the active object, with the controls as they stand."""
    form, item, unit = call.properties, call.context.active_object, _unit(call.context)

    def baked(found: _ActiveDesign, /) -> Outcome[None]:
        x, y, z = (coordinate * unit for coordinate in form.origin)
        placed = msgspec.structs.replace(
            found.settings,
            origin=(x + found.design.substance.width * form.advance, y, z),
            rotation=(form.rotation.x, form.rotation.y, form.rotation.z),
            atlas=Atlas(
                uv_map=form.uv_map,
                space=SurfaceSpace[form.space],
                texels=(form.rows or form.texels, form.texels),
                surroundings=form.surroundings * unit if form.use_surroundings else None,
                pitch=form.pitch * unit if form.pitch else None,
                padding=form.padding,
                subdivided=form.subdivided,
            ),
        )

        def installed(mapped: MappedMaterial, /) -> Outcome[None]:
            settings = msgspec.structs.replace(placed, atlas=msgspec.structs.replace(placed.atlas, uv_map=mapped.atlas.uv_map))
            return mapped.install(call.context, item, name=found.material.name, into=found.material, namespace=call.identity.manifest.id).bind(
                lambda made: _store_design(call, made, found.design, previous=settings)
            )

        return placed.bake(call.context, found.design, draft=form.preview).bind(installed)

    return _required_design(call).bind(baked).map(lambda _: Done())


@Operator.of(SetChoices, invoke=Some(Folder()), draw=Some(SetChoices.draw), icon=Some("EXPORT"))
def export_material_textures(call: Call[SetChoices]) -> Outcome[Answer]:
    """Writes the requested packed files and their MaterialX network."""
    form = call.properties
    profile = profiles()[form.profile]

    def written(found: _ActiveDesign, /) -> Outcome[tuple[Path, ...]]:
        mapped = found.settings.bake(call.context, found.design, tile=None if form.object_atlas else form.texels, channels=profile.properties)
        return mapped.bind(lambda baked: profile.written(baked.maps, call.paths[0], bpy.path.clean_name(found.material.name), periodic=baked.periodic, uv_map=baked.atlas.uv_map))

    return _required_design(call).bind(written).map(Done.wrote)


@Operator.of(Empty, condition=Some(ACTIVE_OBJECT), invoke=Some(Save[Empty](extensions=lambda _: (_EXR,))), icon=Some("EXPORT"))
def export_material_atlas(call: Call[Empty]) -> Outcome[Answer]:
    """Writes the active slot of the actual object's UV atlas as full-precision material properties."""
    return _required_design(call).bind(lambda found: found.settings.bake(call.context, found.design)).bind(lambda mapped: mapped.written(call.paths[0])).map(lambda path: Done.wrote((path,)))


@Operator.of(Chart, condition=Some(ACTIVE_OBJECT), invoke=Some(Open[Chart](extensions=lambda _: (_EXR,))), draw=Some(Chart.draw), icon=Some("IMPORT"))
def import_material_atlas(call: Call[Chart]) -> Outcome[Answer]:
    """Reopens EXR material planes on their recorded UV layer or the selected replacement."""
    path = call.paths[0]
    return (
        MappedMaterial
        .read(path)
        .bind(lambda mapped: mapped.install(call.context, call.context.active_object, name=path.stem, uv_map=call.properties.uv_map, namespace=call.identity.manifest.id))
        .map(lambda _: Done())
    )


# --- [FIELDS]


def _field_controls(layout: bpy.types.UILayout, context: bpy.types.Context, form: FieldChoices, identity: Identity, /) -> None:
    layout.use_property_split = True
    for end in ("least", "most"):
        row = layout.row(align=True)
        seq.iter(lambda lane: row.prop(form, end, index=lane))(range(form.lanes))
    layout.prop(form, "reference")
    if form.reference:
        layout.prop(form, "override_lane")
        if form.reference in _shared(identity, form, context, ""):
            layout.prop(form, "replace")
            if not form.replace:
                return
    field = _FIELDS[form.kind]
    shown = {
        Property: ("property", "lane"),
        Image: ("image", "lane", "space", *(("size", "offset") if form.space != FieldSpace.RASTER.name else ())),
        Noise: ("space", "size", "offset", "octaves", "seed"),
        IdentityField: ("identity_property", "seed"),
        Curvature: ("size", "lane"),
    }.get(field, ("size",))
    seq.iter(partial(layout.prop, form))(("kind", *shown))
    if field is not IdentityField:
        layout.prop(form, "use_range")
        if form.use_range:
            layout.prop(form, "field_range")
    body = layout.column(align=True)
    body.use_property_split = False
    body.label(text=form.bl_rna.properties["curve"].name)
    for point in form.curve:
        row = body.row(align=True)
        row.prop(point, "enabled", text="")
        row.prop(point, "share")
        row.prop(point, "taken")


def _field_dialog(call: Call[FieldChoices], operator: bpy.types.Operator, _event: bpy.types.Event, /) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
    form, unit = call.properties, _unit(call.context)

    def opened(found: _ActiveDesign, /) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
        design = found.design
        step, control, path = next(
            (step, control, path) for step in design.steps for control in step.stage.controls if (path := f"{step.place}.{control.path}") == form.place or form.place.startswith(f"{path}[")
        )
        lane = None if path == form.place else int(form.place.removeprefix(path).strip("[]"))
        whole = design.value(path)
        value = whole if lane is None or isinstance(whole, dict) else design.value(form.place)
        varied = msgspec.convert(value, type=_FieldRange) if isinstance(value, dict) else None
        source = varied.field if varied is not None else _FieldSource()
        law = msgspec.convert(design.fields[source], type=_FieldSource) if isinstance(source, str) else source
        field = _FIELDS[law.kind]
        split = lane if law.lane == "each" else None
        channel = law.lane if isinstance(law.lane, int) else {"each": 4, "luminance": 5}[law.lane]
        points = law.curve
        limit = design.library.listing.interface.records["material_curve"].members["knots"].count
        form.curve.clear()
        for index, share in enumerate(numpy.linspace(0.0, 1.0, limit)):
            point = form.curve.add()
            point.enabled = index < len(points)
            point.share, point.taken = points[index] if point.enabled else (share, share)

        def lanes(end: float | tuple[float, ...] | None, bound: float | None, share: float, /) -> tuple[float, ...]:
            match end:
                case None:
                    base = step.values[control.path]
                    values = base if lane is None else (base[lane],)
                    ends = tuple(number * share if bound is None else bound for number in values)
                case tuple():
                    ends = end if lane is None else (end[lane],)
                case _:
                    ends = (end,)
            return (*ends, *((0.0,) * (4 - len(ends))))

        settings: dict[str, Value] = {
            "least": lanes(varied.least if varied is not None else None, control.usual_least, 0.5),
            "most": lanes(varied.most if varied is not None else None, control.usual_most, 1.5),
            "reference": source if isinstance(source, str) else "",
            "replace": False,
            "override_lane": varied.lane if varied is not None and varied.lane is not None else split if split is not None else -1,
            "kind": law.kind,
            "lane": split if split is not None and not isinstance(source, str) else channel,
            "use_range": varied is not None and field is not IdentityField,
            "field_range": (law.least, law.most) if varied is not None else (0.0, 1.0),
            "space": law.space.name,
            "offset": tuple(coordinate / unit for coordinate in law.offset),
            "seed": int(numpy.uint32(law.seed).view(numpy.int32)),
            "octaves": law.octaves,
        }
        if varied is not None and field in {Curvature, Cavity, Image, Noise}:
            settings["size"] = (law.radius if field in {Curvature, Cavity} else law.scale) / unit
        if law.image:
            settings["image"] = str(design.folder / law.image)
        if law.property:
            name = next(channel.exchange for channel in design.library.listing.properties if channel.name == law.property)
            settings["identity_property" if field is IdentityField else "property"] = name
        return assigned(form, {(key,): member for key, member in settings.items()}).map(lambda _: bpy.types.WindowManager.invoke_props_dialog(operator))

    return _required_design(call).bind(opened)


def _shared(identity: Identity, _form: FieldChoices, context: bpy.types.Context, _text: str, /) -> Iterable[str]:
    return tuple(name for found in _active_design(identity, context).default_value(NOTHING).to_list() for name in found.design.fields)


@Operator.of(
    FieldChoices,
    invoke=Some(Popup(_field_dialog)),
    draw=Some(_field_controls),
    callbacks=Some(lambda identity: {"reference": Callbacks[FieldChoices](search=partial(_shared, identity))}),
    icon=Some("TEXTURE"),
)
def vary_material_control(call: Call[FieldChoices]) -> Outcome[Answer]:
    """Lets one or more channels follow a local or shared field."""
    form, unit = call.properties, _unit(call.context)
    size, space = form.size * unit, FieldSpace[form.space]
    x, y, z = form.offset
    offset = (x * unit, y * unit, z * unit)
    seed = int(numpy.int32(form.seed).view(numpy.uint32))

    def varied(design: Design, /) -> Outcome[Design]:
        least, most = (end[0] if form.lanes == 1 else end[: form.lanes] for end in (form.least, form.most))
        fields = design.fields
        linked = {"least": least, "most": most, "field": form.reference, **({"lane": form.override_lane} if form.override_lane >= 0 else {})}
        if form.reference in fields and not form.replace:
            return design.edited({form.place: linked})
        sources: Mapping[type[Case], Callable[[], Variation[str]]] = {
            Noise: lambda: Noise(size, octaves=form.octaves, seed=seed, offset=offset, space=space),
            Cavity: lambda: Cavity(size),
            Curvature: lambda: Curvature(size, 0.0, (-1.0 if form.lane else 1.0) / size if size else 0.0, lane=form.lane),
            Property: lambda: Property(form.property, lane=form.lane),
            IdentityField: lambda: IdentityField(form.identity_property, seed=seed),
            Image: lambda: Image(bpy.path.abspath(form.image), lane=form.lane, scale=0.0 if space is FieldSpace.RASTER else size, offset=offset, space=space),
        }
        field = sources[_FIELDS[form.kind]]()
        if form.use_range and not isinstance(field, IdentityField):
            field = msgspec.structs.replace(field, least=form.field_range[0], most=form.field_range[1])
        curve = tuple(sorted(((point.share, point.taken) for point in form.curve if point.enabled), key=lambda point: point[0]))
        value = Varying(least, most, field, curve=curve).document(design.library.listing)
        if not form.reference:
            return design.edited({form.place: value})
        return design.edited({"fields": {**fields, form.reference: value["field"]}, form.place: linked})

    return _changed(call, varied)


@Operator.of(StagePlace, icon=Some("X"))
def clear_material_entry(call: Call[StagePlace]) -> Outcome[Answer]:
    """Removes a stage or returns one control or channel to its preset value."""
    return _changed(call, lambda design: design.edited({call.properties.place: None}))


def _changed[T: bpy.types.PropertyGroup](call: Call[T], change: Callable[[Design], Outcome[Design]], /) -> Outcome[Answer]:
    return _required_design(call).bind(lambda found: found.changed(call, change)).map(lambda _: Done())


# --- [STATE]


_DESIGNS: Final = Resource[_DesignSession](made=_DesignSession.held)


@cache
def _store(namespace: str, /) -> RecordProperty[_DesignSettings]:
    return RecordProperty.of(namespace, "design", msgspec.msgpack.Decoder(_DesignSettings))


def _unit(context: bpy.types.Context, /) -> float:
    return length_scale(context.scene.unit_settings) if context.scene is not None else 1.0


def _members(design: Design, prefix: str, /) -> Iterable[tuple[str, Control, tuple[float, ...], tuple[float, ...]]]:
    """Projects each fixed control or fixed lane of a mixed vector into one Blender property."""
    for index, step in enumerate(design.steps):
        preset = step.stage.bases[step.base].values if step.base is not None else {}
        for control in step.stage.controls:
            key, place = f"{prefix}.{index}.{control.offset}", f"{step.place}.{control.path}"
            value = step.values[control.path]
            usual = preset.get(control.path, control.initial)
            if control.path not in step.varying:
                yield key, msgspec.structs.replace(control, path=place), value, usual
            elif control.lanes > 1 and isinstance(stated := design.value(place), list):
                for lane, number in enumerate(stated):
                    if isinstance(number, int | float):
                        yield f"{key}.{lane}", msgspec.structs.replace(control, path=f"{place}[{lane}]", lanes=1, color=False), (value[lane],), (usual[lane],)


def _active_design(identity: Identity, context: bpy.types.Context, /, *, editable: bool = False) -> Outcome[Option[_ActiveDesign]]:
    """Opens the native document and applies pending property edits only for an authoring operation."""
    match context.active_object:
        case bpy.types.Object(active_material=bpy.types.Material() as material):
            store = _store(identity.manifest.id)
        case _:
            return Ok(NOTHING)

    def opened(stated: Option[_DesignSettings], /) -> Outcome[Option[_ActiveDesign]]:
        if not isinstance(stated, Some):
            return Ok(NOTHING)
        settings = stated.value

        def edited(design: Design, /) -> Outcome[Design]:
            changes = {
                control.path: _document_value(live, control, settings.units)
                for key, control, value, _ in _members(design, store.name)
                if (live := material.get(key)) is not None and not numpy.array_equal(live, _native(value, control, settings.units))
            }
            return design.edited(changes)

        source = _DESIGNS[identity].design(settings.text, settings.folder)
        return (source.bind(edited) if editable else source).map(lambda design: Some(_ActiveDesign(material, design, settings)))

    return store.read(material).bind(opened)


def _required_design[T: bpy.types.PropertyGroup](call: Call[T], /) -> Outcome[_ActiveDesign]:
    return _active_design(call.identity, call.context, editable=True).bind(lambda found: found.to_result_with(lambda: Fault.of(Reason.ABSENT, call.context, member="material design")))


def _store_design[T: bpy.types.PropertyGroup](call: Call[T], material: bpy.types.Material, design: Design, /, *, previous: _DesignSettings) -> Outcome[None]:
    """Stores the canonical document and exposes the fixed controls owned by this material editor."""
    store, unit = _store(call.identity.manifest.id), _unit(call.context)
    members = {key: (control, value, usual) for key, control, value, usual in _members(design, store.name)}

    def controls() -> None:
        keys = material.id_properties_ensure().keys()
        obsolete = tuple(key for key in keys if key.startswith(f"{store.name}.") and key not in members)
        seq.iter(material.pop)(obsolete)
        for key, (control, value, base) in members.items():
            material[key] = _native(value, control, unit)
            seq.iter(partial(_describe, control, _native(base, control, unit), unit))(option.of_optional(material.id_properties_ui(key)).to_list())

    settings = msgspec.structs.replace(previous, text=design.text, folder=str(design.folder), units=unit)
    return bpy_call(material, controls).bind(lambda _: store.write(material, settings))


def _new_material[T: bpy.types.PropertyGroup](call: Call[T], design: Design, name: str, /) -> Outcome[None]:
    item = call.context.active_object
    if item is None:
        return Error(Fault.of(Reason.ABSENT, call.context, member="active_object"))
    with ExitStack() as scope:
        return commit(
            build_id(bpy_call(name, bpy.data.materials.new, name), Ok, Some(scope)).bind(
                lambda made: _store_design(call, made, design, previous=_DesignSettings(text=design.text)).bind(lambda _: assign_material(scope, item, made))
            ),
            scope,
        )


# --- [CONTROLS]


@cache
def _properties() -> tuple[EnumItem, ...]:
    listed = packaged_listing().map(lambda listing: listing.channels).default_value({})
    return enum_items((name, label(name), channel.meaning) for name, channel in listed.items() if not channel.derived)


@cache
def _presets(*, single: bool = False) -> tuple[tuple[str, str], ...]:
    """Lists catalog stages and presets with their sources for native text search."""
    listed = packaged_listing().map(lambda listing: listing.stages).default_value({})
    return tuple(
        (name, label(stage.role)) if preset is None else (f"{name}.{preset.name}", " · ".join(filter(None, (label(stage.role), preset.source))))
        for name, stage in sorted(listed.items(), key=lambda row: (row[1].role, row[0]))
        if not single or stage.surfaces == 1
        for preset in (None, *stage.settings)
    )


def _native(lanes: Iterable[float], control: Control, unit: float, /) -> float | tuple[float, ...]:
    """Returns values in scene units or a unique Blender item index for each named choice."""
    numbers = tuple(_lane(control, unit, lane) for lane in lanes)
    return numbers if control.lanes > 1 else numbers[0]


def _lane(control: Control, unit: float, value: float, /) -> float:
    number = control.number(value)
    if control.cases:
        return next(index for index, case in enumerate(control.cases) if case.value == number)
    if control.code == "m":
        return number / unit
    return float(number) if isinstance(number, int) and control.scalar == "uint32" else number


def _document_value(live: object, control: Control, unit: float, /) -> object:
    if control.cases and isinstance(live, int):
        return control.cases[live].name
    value = numpy.asarray(live)
    return (value * unit if control.code == "m" else value).tolist()


def _describe(control: Control, usual: float | tuple[float, ...], unit: float, shown: IDPropertyUIManager, /) -> None:
    shown.clear()
    if control.cases:
        shown.update(items=[(case.name, label(case.name), "") for case in control.cases], default=usual, description=control.meaning)
    else:
        least, most, soft_least, soft_most = (None if bound is None else _lane(control, unit, bound) for bound in (control.least, control.most, control.usual_least, control.usual_most))
        subtype = "COLOR" if control.color else _SUBTYPES.get(control.code, "NONE")
        shown.update(min=least, max=most, soft_min=soft_least, soft_max=soft_most, subtype=subtype, default=usual, description=control.meaning)
        if numpy.dtype(control.scalar).kind == "f":
            stated = numpy.abs(numpy.atleast_1d(usual))
            shown.update(precision=min(numpy.finfo(numpy.float32).precision, max(3, 2 - floor(log10(numpy.min(stated, initial=1.0, where=stated > 0.0))))))


def _sections(identity: Identity, layout: bpy.types.UILayout, _holder: BpyStruct, context: bpy.types.Context, /) -> None:

    def press(under: bpy.types.UILayout, command: Command, title: str = "", icon: "rna_enums.IconItems | None" = None, /, **values: OperatorValue) -> None:
        identity.telemetry.faulted(operator_button(under, identity, Placement(command, values), {"text": title, "icon": icon or command.icon.default_value("NONE")}))

    prefix = _store(identity.manifest.id).name

    def control_row(found: _ActiveDesign, index: int, changed: frozenset[str], under: bpy.types.UILayout, title: str, control: Control, /) -> None:
        step = found.design.steps[index]
        key, place = f"{prefix}.{index}.{control.offset}", f"{step.place}.{control.path}"
        varies = control.path in step.varying
        variable = not control.cases
        row, body = under.panel(key, default_closed=True) if variable and control.lanes > 1 else (under.row(align=True), None)
        if not varies and key in found.material:
            row.prop(found.material, f'["{key}"]', text=title, translate=False)
        else:
            row.label(text=title, translate=False)
        if variable:
            press(row, vary_material_control, place=place, lanes=control.lanes)
        if control.path in changed or (key in found.material and not numpy.array_equal(found.material[key], _native(step.values[control.path], control, found.settings.units))):
            press(row, clear_material_entry, place=place)
        if body is not None:
            for lane, value in enumerate(step.values[control.path]):
                part = body.row(align=True)
                target = f"{place}[{lane}]"
                member = f"{key}.{lane}" if varies else key
                if member in found.material:
                    part.prop(found.material, f'["{member}"]', index=-1 if varies else lane, text=str(lane + 1))
                else:
                    part.label(text=f"{lane + 1}    {value:g}", translate=False)
                press(part, vary_material_control, place=target, lanes=1)
                press(part, clear_material_entry, place=target)

    def shown(found: _ActiveDesign, /) -> None:
        settings, design = found.settings, found.design
        counts = Counter(step.position[0] for step in design.steps)
        for index, step in enumerate(design.steps):
            chain, at = step.position
            header, body = layout.panel(f"{prefix}.{index}", default_closed=index > 0)
            title = label(step.stage.name)
            parts = (step.name, title, label(step.base) if step.base is not None else None)
            header.label(text=f"{index + 1}. {', '.join(filter(None, parts))}", translate=False)
            if at:
                press(header, move_material_stage, "", "TRIA_UP", place=step.place, direction=-1)
            if at + 1 < counts[chain]:
                press(header, move_material_stage, "", "TRIA_DOWN", place=step.place, direction=1)
            if body is not None:
                for title, prior in (("On", step.before), ("With", step.second)):
                    if prior is not None:
                        body.label(text=f"{title} {prior + 1}  {design.steps[prior].name or ''}", translate=False)
                actions = body.row(align=True)
                press(actions, material_stage, "Add to Chain", place=chain)
                if step.top_level:
                    press(actions, measure_after_stage, "Measure Relief Here", place=step.place)
                links = {name: value for name, key in (("on", "on"), ("second", "with")) if isinstance(value := design.value(f"{step.place}.{key}"), str)}
                press(actions, material_stage, "Edit Stage", "GREASEPENCIL", editing=True, place=step.place, stage=step.stage.name, result=step.name or "", **links)
                press(actions, clear_material_entry, place=step.place)
                _controls(body, partial(control_row, found, index, step.changed), f"{prefix}.{index}", tuple((control.steps, control) for control in step.stage.controls))
            if index + 1 == design.formation:
                layout.label(text="Relief measured here", icon="MOD_DISPLACE")
        rows, columns = settings.atlas.shape
        units = _unit(context)
        bake: dict[str, OperatorValue] = {
            "texels": columns,
            "rows": 0 if rows == columns else rows,
            "uv_map": settings.atlas.uv_map,
            "space": settings.atlas.space.name,
            "origin": tuple(value / units for value in settings.origin),
            "rotation": settings.rotation,
            "pitch": (settings.atlas.pitch or 0.0) / units,
            "padding": settings.atlas.padding,
            "subdivided": settings.atlas.subdivided,
            "use_surroundings": settings.atlas.surroundings is not None,
            **({"surroundings": settings.atlas.surroundings / units} if settings.atlas.surroundings is not None else {}),
        }
        press(layout, bake_material_design, "Draft Material", preview=True, **bake)
        press(layout, bake_material_design, "Bake Material", **bake)
        press(layout, bake_material_design, "Next Sample", advance=True, **bake)
        press(layout, export_material_atlas, "Export Object Atlas")
        press(layout, export_material_textures, "Export Texture Set")
        press(layout, save_material_design, "Save Material Design")

    press(layout, import_material_atlas, "Import Material Atlas")
    match packaged_listing().bind(lambda _: _active_design(identity, context)):
        case Ok(active):
            press(layout, material_stage, "Add Material Stage")
            press(layout, open_material_design, "Open Material Design")
            seq.iter(shown)(active.to_list())
        case Error(faults):
            layout.label_multiline(text=faults[0].message)


def _controls(layout: bpy.types.UILayout, row: Callable[[bpy.types.UILayout, str, Control], None], place: str, rows: tuple[tuple[tuple[str | int, ...], Control], ...], /) -> None:
    """Draws the controls of one record in the order of the record, those inside another under its name."""
    layout.use_property_split = True
    for name, group in groupby(rows, key=lambda row: row[0][0]):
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

__all__ = ["DesignRows"]
