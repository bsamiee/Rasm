"""The design of a material and how it bakes, with the operators that bake, export and reopen it."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from functools import cache, partial
from pathlib import Path
from typing import Annotated, ClassVar, Final, Self, Unpack

import bpy
from expression import Ok, option
from expression.collections import seq
from mathutils import Euler
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.file_browser import OpenFiles, OpenFolder, SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.values import length_scale
from rasm.materials.baking.positions import SurfaceSpace
from rasm.materials.baking.surfaces import BakeSettings, install_maps
from rasm.materials.designs.trees import DesignTree
from rasm.materials.slots import assign_material
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.names import label
from rasm.records.progress import run_steps
from rasm.records.transactions import commit
from rasm.textures.materials.designs import Design
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Role
from rasm.textures.materials.maps import MaterialMaps
from rasm.textures.materials.profiles import Delivery, TextureProfile
from rasm.textures.materials.programs import RasterOptions, Tile

# --- [VALUES] ---------------------------------------------------------------------------

_EXR: Final = ".exr"

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialDesign(bpy.types.PropertyGroup):
    """The design of a material, and how it lies on the object that wears it."""

    attachment: ClassVar["Attachment[MaterialDesign]"]
    tree: Annotated[
        bpy.types.NodeTree | None,
        bpy.props.PointerProperty(name="Design", description="Stages and fields that form the material", type=bpy.types.NodeTree, poll=lambda _owner, tree: isinstance(tree, DesignTree)),
    ]
    uv_map: Annotated[str, bpy.props.StringProperty(name="UV Map", description="Blank uses the active UV map")]
    space: Annotated[str, bpy.props.EnumProperty(name="Coordinates", items=enum_items(SurfaceSpace), default=SurfaceSpace.OBJECT.name)]
    origin: Annotated[tuple[float, float, float], bpy.props.FloatVectorProperty(name="Origin", subtype="TRANSLATION", size=3)]
    rotation: Annotated[Euler, bpy.props.FloatVectorProperty(name="Rotation", subtype="EULER", size=3)]
    columns: Annotated[int, bpy.props.IntProperty(name="Columns", min=16, soft_min=256, soft_max=8192, max=16384, default=Tile().shape[1])]
    rows: Annotated[int, bpy.props.IntProperty(name="Rows", description="Zero uses the number of columns", min=0, soft_max=8192, max=16384)]
    pitch: Annotated[float, bpy.props.FloatProperty(name="Pitch", description="Distance per texel, zero measures it from the UV map", min=0.0, subtype="DISTANCE", precision=6)]
    margin: Annotated[int, bpy.props.IntProperty(name="Margin", description="Texels extended past the edges of the UV map", min=0, default=BakeSettings().padding)]
    use_surroundings: Annotated[bool, bpy.props.BoolProperty(name="Surroundings", description="Let wear follow the object's own form and the scene around it")]
    surroundings: Annotated[
        float, bpy.props.FloatProperty(name="Reach", description="Distance within which the object and the scene hide the sky", min=0.001, soft_max=2.0, default=0.25, subtype="DISTANCE")
    ]
    use_adaptive_subdivision: Annotated[bool, bpy.props.BoolProperty(name="Adaptive Subdivision", description="Dice the object to two texels when it renders, so relief shows in its outline")]

    @property
    def design_tree(self) -> DesignTree | None:
        """The tree, none for a material without a design."""
        return self.tree if isinstance(self.tree, DesignTree) else None

    def settings(self, unit: float, /) -> BakeSettings:
        """Reads how the object is sampled, `unit` the meters of one scene unit."""
        return BakeSettings(
            uv_map=self.uv_map,
            space=SurfaceSpace[self.space],
            texels=(self.rows or self.columns, self.columns),
            surroundings=self.surroundings * unit if self.use_surroundings else None,
            pitch=self.pitch * unit or None,
            padding=self.margin,
            subdivided=self.use_adaptive_subdivision,
        )

    def lay(self, unit: float, /) -> RasterOptions:
        """Reads where the material lies on the object."""
        x, y, z = (coordinate * unit for coordinate in self.origin)
        turn = self.rotation.to_quaternion()
        return {"origin": (x, y, z), "turn": (turn.x, turn.y, turn.z, turn.w)}

    # --- [BAKES]

    def bake(self, context: bpy.types.Context, library: MaterialLibrary, receiver: bpy.types.Object, /, *, draft: bool = False) -> Outcome[MaterialMaps]:
        """Forms the design over an object, with the attributes painted on its mesh."""
        unit = _unit(context)
        settings = self.settings(unit).draft if draft else self.settings(unit)

        def baked(tree: DesignTree, /) -> Outcome[MaterialMaps]:
            slot = receiver.active_material_index if receiver.material_slots else None
            domain = settings.domain(context, receiver, slot=slot, attributes=tuple(sorted(tree.attributes)))
            return domain.bind(lambda held: tree.design(library, attributes=held.attributes).bind(lambda design: settings.bake(held, design, **self.lay(unit))))

        return self.required.bind(baked)

    def tile(self, context: bpy.types.Context, library: MaterialLibrary, /, *, texels: int, **options: Unpack[RasterOptions]) -> Outcome[MaterialMaps]:
        """Forms the design over a plane that repeats, where a control that follows a painted attribute keeps its own value."""
        laid: RasterOptions = {**self.lay(_unit(context)), **options}
        program = self.required.bind(lambda tree: tree.design(library, attributes={})).bind(Design.program)
        return program.bind(lambda held: held.raster(Tile(texels), **laid)).bind(lambda raster: raster.maps())

    @property
    def required(self) -> Outcome[DesignTree]:
        """The tree, or a fault naming the material that has none."""
        return option.of_optional(self.design_tree).to_result_with(lambda: Fault.of(Reason.ABSENT, self.id_data, member="material design"))


MaterialDesign.attachment = Attachment(key="design", form=MaterialDesign, owner=bpy.types.Material)


class _Session(msgspec.Struct, frozen=True, eq=False):
    """The shader library of one enabled extension, opened when first used."""

    library: Callable[[], Outcome[MaterialLibrary]]

    @classmethod
    @contextmanager
    def held(cls, addon: Addon, /) -> Generator[Self]:
        """Keeps the library open until the extension is disabled."""

        @cache
        def library() -> Outcome[MaterialLibrary]:
            return MaterialLibrary.open(archives=Path(bpy.utils.extension_path_user(addon.package, path="material_pipelines", create=True)))

        try:
            yield cls(library)
        finally:
            library.cache_clear()


LIBRARY: Final = Resource[_Session](made=_Session.held)


class BakeChoices(bpy.types.PropertyGroup):
    """What one press of a bake button asks for."""

    draft: Annotated[bool, bpy.props.BoolProperty(name="Draft", description="Bake one quarter of the rows and columns", options={"SKIP_SAVE"})]
    advance: Annotated[bool, bpy.props.BoolProperty(name="Next Sample", description="Shift the origin by one width of the material", options={"SKIP_SAVE"})]


class ReceivingMap(bpy.types.PropertyGroup):
    """The receiving UV map on the evaluated mesh."""

    uv_map: Annotated[str, bpy.props.StringProperty(name="UV Map", description="Blank uses the stored map or the active one", options={"SKIP_SAVE"})]


class SetChoices(bpy.types.PropertyGroup):
    """Program and size of an exported texture set."""

    profile: Annotated[str, bpy.props.EnumProperty(name="Files for", items=enum_items((name, label(name), "") for name in TextureProfile.named()))]
    texels: Annotated[int, bpy.props.IntProperty(name="Texels", description="Side of the images", min=16, soft_min=256, soft_max=8192, max=16384, default=Tile().shape[1])]
    use_object: Annotated[bool, bpy.props.BoolProperty(name="Object", description="Use the active object and the bake settings of its material")]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [MATERIALS]


def active_design(addon: Addon, context: bpy.types.Context, /) -> Outcome[tuple[bpy.types.Material, MaterialDesign]]:
    """Reads the design of the material an editor shows, or of the active object's material."""
    shown = getattr(context, "material", None)
    material = shown if isinstance(shown, bpy.types.Material) else context.active_object.active_material if context.active_object is not None else None
    held = option.of_optional(material).to_result_with(lambda: Fault.of(Reason.ABSENT, context, member="active material"))
    return held.bind(lambda found: MaterialDesign.attachment.read(addon, found).map(lambda design: (found, design)))


def designed_material(addon: Addon, receiver: bpy.types.Object, tree: DesignTree, /) -> Outcome[bpy.types.Material]:
    """Gives an object a new material that holds a design."""

    def designed(scope: ExitStack, material: bpy.types.Material, /) -> Outcome[bpy.types.Material]:
        def held(design: MaterialDesign, /) -> Outcome[bpy.types.Material]:
            design.tree = tree
            return assign_material(scope, receiver, material).map(lambda _: material)

        return MaterialDesign.attachment.read(addon, material).bind(held)

    with ExitStack() as scope:
        return commit(build_id(bpy_call(tree, bpy.data.materials.new, tree.name), partial(designed, scope), scope), scope)


def receiving_maps(layout: bpy.types.UILayout, context: bpy.types.Context, holder: MaterialDesign | ReceivingMap, /) -> None:
    """Offers the UV maps of the evaluated mesh, those a modifier makes included."""
    item = context.active_object
    data = item.evaluated_get(context.evaluated_depsgraph_get()).data if item is not None else None
    if isinstance(data, bpy.types.Mesh):
        layout.prop_search(holder, "uv_map", data, "uv_layers")


def _unit(context: bpy.types.Context, /) -> float:
    return length_scale(context.scene.unit_settings) if context.scene is not None else 1.0


def _receiver(context: bpy.types.Context, /) -> Outcome[bpy.types.Object]:
    return option.of_optional(context.active_object).to_result_with(lambda: Fault.of(Reason.ABSENT, context, member="active object"))


def _width(design: Design, /) -> float:
    substances = (step.stage.width for step in reversed(design.steps) if step.stage.role is Role.SUBSTANCE)
    return next(substances, design.steps[-1].stage.width)


# --- [COMMANDS]


@Operator.of(BakeChoices, condition=ACTIVE_OBJECT, icon="RENDER_STILL")
def bake_material_design(call: Call[BakeChoices]) -> Outcome[OperatorResult]:
    """Bakes the design of the active material over the active object, with the controls as they stand."""
    form, unit = call.properties, _unit(call.context)

    def advanced(library: MaterialLibrary, held: MaterialDesign, /) -> Outcome[None]:
        def shifted(design: Design, /) -> None:
            held.origin[0] += _width(design) / unit

        return held.required.bind(lambda tree: tree.design(library, attributes={})).map(shifted) if form.advance else Ok(None)

    def baked(library: MaterialLibrary, material: bpy.types.Material, held: MaterialDesign, receiver: bpy.types.Object, /) -> Outcome[None]:
        def installed(maps: MaterialMaps, /) -> Outcome[None]:
            placed = install_maps(call.context, maps, receiver, name=material.name, into=material, namespace=call.addon.manifest.id)
            return placed.bind(lambda shown: MaterialDesign.attachment.read(call.addon, shown)).map(lambda design: setattr(design, "uv_map", maps.uv_map or ""))

        return advanced(library, held).bind(lambda _: held.bake(call.context, library, receiver, draft=form.draft)).bind(installed)

    return (
        LIBRARY[call.addon]
        .library()
        .bind(lambda library: active_design(call.addon, call.context).bind(lambda found: _receiver(call.context).bind(lambda receiver: baked(library, *found, receiver))))
        .map(lambda _: Finished())
    )


def _set_controls(layout: bpy.types.UILayout, _context: bpy.types.Context, form: SetChoices, _addon: Addon, /) -> None:
    seq.iter(partial(layout.prop, form))(("profile", "use_object", *(() if form.use_object else ("texels",))))


@Operator.of(SetChoices, invoke=OpenFolder(), draw=_set_controls, icon="EXPORT")
def export_material_textures(call: Call[SetChoices]) -> Outcome[OperatorResult]:
    """Writes the requested packed files and their MaterialX network."""
    form = call.properties
    profile = TextureProfile.named()[form.profile]

    def written(library: MaterialLibrary, material: bpy.types.Material, held: MaterialDesign, /) -> Outcome[Delivery]:
        maps = _receiver(call.context).bind(partial(held.bake, call.context, library)) if form.use_object else held.tile(call.context, library, texels=form.texels)
        return maps.bind(lambda baked: run_steps(profile.write(baked, call.paths[0], bpy.path.clean_name(material.name))))

    def reported(design: MaterialDesign, delivery: Delivery, /) -> Finished:
        painted = frozenset[str]() if form.use_object or design.design_tree is None else design.design_tree.attributes
        kept = tuple(("WARNING", f"A repeating set has no mesh to read {name} from, so what follows it keeps its own value") for name in sorted(painted))
        done = Finished.wrote(delivery.paths)
        return msgspec.structs.replace(done, reports=(*done.reports, *kept), skipped=(*done.skipped, *delivery.losses))

    found = active_design(call.addon, call.context)
    return LIBRARY[call.addon].library().bind(lambda library: found.bind(lambda pair: written(library, *pair).map(partial(reported, pair[1]))))


@Operator.of(condition=ACTIVE_OBJECT, invoke=SaveFile(extensions=lambda _: (_EXR,)), icon="EXPORT")
def export_material_atlas(call: Call) -> Outcome[OperatorResult]:
    """Writes the active slot of the active object's UV map as full-precision material properties."""

    def written(library: MaterialLibrary, held: MaterialDesign, receiver: bpy.types.Object, /) -> Outcome[Path]:
        return held.bake(call.context, library, receiver).bind(lambda baked: baked.write(call.paths[0]))

    found = active_design(call.addon, call.context).bind(lambda pair: _receiver(call.context).map(lambda receiver: (pair[1], receiver)))
    return LIBRARY[call.addon].library().bind(lambda library: found.bind(lambda pair: written(library, *pair))).map(lambda path: Finished.wrote((path,)))


@Operator.of(
    ReceivingMap, condition=ACTIVE_OBJECT, invoke=OpenFiles[ReceivingMap](extensions=lambda _: (_EXR,)), draw=lambda layout, context, form, _addon: receiving_maps(layout, context, form), icon="IMPORT"
)
def import_material_atlas(call: Call[ReceivingMap]) -> Outcome[OperatorResult]:
    """Reopens EXR material planes on their recorded UV map or the selected replacement."""
    path = call.paths[0]

    def installed(maps: MaterialMaps, receiver: bpy.types.Object, /) -> Outcome[bpy.types.Material]:
        return install_maps(call.context, maps, receiver, name=path.stem, uv_map=call.properties.uv_map, namespace=call.addon.manifest.id)

    return MaterialMaps.read(path).bind(lambda maps: _receiver(call.context).bind(partial(installed, maps))).map(lambda _: Finished())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialDesign", "active_design", "designed_material"]
