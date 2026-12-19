"""Owned shading setups and the texture set file-browser operator."""

from contextlib import ExitStack
from enum import IntEnum
from functools import partial
from itertools import starmap
from pathlib import Path
from typing import Annotated, ClassVar, Final, get_args, Literal, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason
from rasm.records.fields import Case, label, NonNegative, Unit

from ..commands.invocations import Open
from ..commands.operators import Answer, Call, Done, Operator, ReportEntry, Unchanged
from ..data.ids.ownership import copied_block, Ownership, retained, Saved
from ..data.ids.references import IdName
from ..data.lifecycle.identity import Identity
from ..data.lifecycle.registration import Acquisitions
from ..data.rna.conditions import Present, Scenes
from ..data.rna.descriptors import Descriptor, written
from ..data.rna.enums import choices
from ..data.rna.snapshots import Applied, Snapshot
from ..errors import HostReason
from ..nodes.terms import Expr, Term
from ..nodes.trees import emptied, tree_of
from ..scene.objects import ObjectState, targets
from ..settings.storage import Stored
from .closures import bsdf, color_matrix, surface
from .textures import DisplacementMap, FIELDS, image_texture, Textured, TextureProjection

type ShadingSetup = Textured | Clay | Emissive | Utility

ACTIVE: Final = Descriptor.of(bpy.types.ViewLayer, ("objects", "active"), bpy.types.PointerProperty)
IMAGE_EXTENSIONS: Final[tuple[str, ...]] = tuple(sorted(bpy.path.__dict__["extensions_image"]))


class DataPass(IntEnum):
    """Shader AOV purpose, its AOV named after the member."""

    DEPTH = 1, Expr(kind=bpy.types.ShaderNodeCameraData, socket="View Z Depth")
    POSITION = 2, Expr(kind=bpy.types.ShaderNodeNewGeometry, socket="Position", socket_type=bpy.types.NodeSocketVector)
    REFERENCE = 3, Expr(kind=bpy.types.ShaderNodeAttribute, members={"attribute_name": "rest_position"}, socket="Vector", socket_type=bpy.types.NodeSocketVector)

    source: Expr

    def __new__(cls, value: int, source: Expr) -> Self:
        """Pair a pass with its unlit shader expression."""
        member = int.__new__(cls, value)
        member._value_, member.source = value, source
        return member

    @property
    def kind(self) -> Literal["VALUE", "COLOR"]:
        """AOV type the source output's socket shape takes."""
        return "VALUE" if self.source.socket_type is bpy.types.NodeSocketFloat else "COLOR"


class Clay(Case, frozen=True, kw_only=True):
    """Plain Principled surface shared by layer overrides."""

    ownership: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="clay", saved=Saved.USED)
    color: tuple[float, float, float] = (0.8, 0.8, 0.8)
    roughness: Unit = 0.5


class Emissive(Case, frozen=True, kw_only=True):
    """Emission surface from color or image."""

    ownership: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="emissive", saved=Saved.USED, single=False)
    color: tuple[float, float, float] = (1.0, 1.0, 1.0)
    strength: NonNegative = 1.0
    image: str | None = None


class Utility(Case, frozen=True, kw_only=True):
    """Data passes written through shader AOVs beside black surface."""

    ownership: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="data", saved=Saved.USED)
    passes: frozenset[DataPass] = frozenset(DataPass)


class Materials(msgspec.Struct, frozen=True, kw_only=True):
    """Setup ownerships, color matrix group, and texture set operator."""

    @staticmethod
    def acquisitions(_identity: Identity, /) -> Acquisitions:
        """Returns the ownership of each setup case, matrix group, and texture set operator."""
        return (*(case.ownership for case in get_args(ShadingSetup.__value__)), FIELDS, color_matrix.group, texture_setup)


def shaded(held: bpy.types.Material, setup: ShadingSetup, identity: Identity, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.Material]:
    """Installs a setup's surface, displacement, and shader passes."""

    def emission(color: Term, strength: float) -> Expr:
        return Expr.of(bpy.types.ShaderNodeEmission, color, strength, socket_type=bpy.types.NodeSocketShader)

    match setup:
        case Textured():
            shader, displaced = setup.shader()
            return surface(held, shader, identity, displacement=displaced, scope=scope)
        case Clay(color=color, roughness=roughness):
            return surface(held, bsdf({"Base Color": (*color, 1.0), "Roughness": roughness}), identity, scope=scope)
        case Emissive(color=color, strength=strength, image=path):
            return surface(held, emission((*color, 1.0) if path is None else image_texture(Path(path)), strength), identity, scope=scope)
        case Utility(passes=passes):
            aovs = (Expr(kind=bpy.types.ShaderNodeOutputAOV, inputs=((member.kind.title(), member.source),), members={"aov_name": member.name.lower()}) for member in sorted(passes))
            return surface(held, emission((0.0, 0.0, 0.0, 1.0), 0.0), identity, aovs=aovs, scope=scope)


def material(setup: ShadingSetup, identity: Identity, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.Material]:
    """Reuses a persistent material or prepares an isolated material for the supplied scope."""
    store = stored(identity)
    owner = setup.ownership

    with ExitStack() as rollback:

        def reused(held: bpy.types.Material) -> Outcome[bpy.types.Material]:
            if scope.is_none():
                return Ok(held)
            return copied_block(held).bind(lambda work: owner.owned(identity, work, slot=Some(work.session_uid), scope=Some(rollback)))

        def created() -> Outcome[bpy.types.Material]:
            return (
                catch(bpy.data.materials.new, exception=RuntimeError)(label(owner.key))
                .map_error(partial(Fault.of, HostReason.REFUSED, owner.key))
                .bind(lambda fresh: owner.owned(identity, fresh, filled=emptied, scope=Some(rollback), slot=Some(fresh.session_uid) if scope.is_some() else NOTHING))
            )

        def configured(held: bpy.types.Material) -> Outcome[bpy.types.Material]:
            return shaded(held, setup, identity, scope=Some(rollback)).bind(lambda _: tree_of(held)).bind(lambda tree: store.write(tree, setup)).map(lambda _: held)

        return retained(owner.reused(identity).map(reused).default_with(created).bind(configured), rollback, scope)


def stored(identity: Identity) -> Stored[ShadingSetup]:
    """Returns the store of the shading setup an owned material tree holds."""
    return Stored.keyed(identity, "shading", msgspec.msgpack.Decoder(ShadingSetup))


def referenced(scene: bpy.types.Scene, context: bpy.types.Context) -> Outcome[tuple[Applied, ...]]:
    """Enables rest position attribute on every scene object."""
    return joined(
        lambda reconcile, pairs: accumulated(starmap(reconcile, pairs)),
        ObjectState(values=Some(Snapshot.of(bpy.types.Object, {("add_rest_position_attribute",): True}))).prepared(),
        targets(Scenes(names=(scene.name,)), context),
    )


class TextureImport(bpy.types.PropertyGroup):
    """Texture placement and relief controls in the file browser."""

    openpbr: Annotated[bool, bpy.props.BoolProperty(name="OpenPBR", description="Use OpenPBR shading and native map values in place of Principled BSDF", default=True)]
    projection: Annotated[
        str, bpy.props.EnumProperty(name="Projection", items=choices((mode.name, label(mode.name.lower()), mode.value) for mode in TextureProjection), default=TextureProjection.FLAT.name)
    ]
    projection_blend: Annotated[float, bpy.props.FloatProperty(name="Box Blend", min=0.0, max=1.0, subtype="FACTOR")]
    uv_map: Annotated[str, bpy.props.StringProperty(name="UV Map", description="UV layer used by image sampling and tangent normals")]
    repeat: Annotated[tuple[float, float], bpy.props.FloatVectorProperty(name="Repeat", size=2, default=(1.0, 1.0))]
    opacity_channel: Annotated[str, bpy.props.EnumProperty(name="Opacity Channel", items=choices((channel, channel, None) for channel in ("Color", "Alpha")), default="Color")]
    deform: Annotated[bool, bpy.props.BoolProperty(name="Displacement", description="Use the selected height map for material displacement")]
    displacement_scale: Annotated[float, bpy.props.FloatProperty(name="Scale", subtype="DISTANCE", default=1.0)]
    displacement_midlevel: Annotated[float, bpy.props.FloatProperty(name="Midlevel", description="Texture value at rest", default=0.5)]


def _texture_controls(layout: bpy.types.UILayout, context: bpy.types.Context, setup: TextureImport, _identity: Identity, /) -> None:
    layout.prop(setup, "openpbr")
    layout.prop(setup, "projection")
    match TextureProjection[setup.projection], context.active_object:
        case TextureProjection.BOX, _:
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
    relief.prop(setup, "displacement_midlevel")


def _assigned(scope: ExitStack, item: bpy.types.Object, held: bpy.types.Material, /) -> Outcome[None]:
    data = item.data

    def active() -> Outcome[None]:
        slot = item.material_slots[item.active_material_index or 0]
        linked = written(slot, ("link",), "OBJECT") if data is not None and data.users > 1 else Ok(NOTHING)
        return (
            linked
            .map(lambda prior: prior.map(lambda value: scope.callback(written, slot, ("link",), value)))
            .bind(lambda _: written(slot, ("material",), IdName.of(held)))
            .map(lambda prior: prior.map(lambda value: scope.callback(written, slot, ("material",), value)))
            .map(lambda _: None)
        )

    if item.material_slots:
        return active()
    if data is None:
        return Error(Fault.of(Reason.ABSENT, item, member="material_slots"))

    def opened(collection: Descriptor[bpy.types.CollectionProperty], /) -> Outcome[None]:
        slots: bpy.types.IDMaterials = getattr(data, collection.prop.identifier)
        return (
            catch(slots.append, exception=RuntimeError)(None)
            .map_error(partial(Fault.of, HostReason.REFUSED, item, member="material_slots"))
            .map(lambda _: scope.callback(slots.pop))
            .bind(lambda _: active())
        )

    return Descriptor.resolve(data, ("materials",), bpy.types.CollectionProperty).bind(opened)


@Operator.of(TextureImport, condition=Some(Present(descriptor=ACTIVE)), invoke=Some(Open[TextureImport](extensions=lambda _: IMAGE_EXTENSIONS)), draw=Some(_texture_controls))
def texture_setup(call: Call[TextureImport]) -> Outcome[Answer]:
    """Builds texture set material from chosen files into active object's active slot, noting unmatched files."""

    def assigned(setup: Textured, unmatched: tuple[Path, ...]) -> Outcome[Answer]:
        if not setup.maps:
            return Ok(Unchanged(reason="No chosen file matches a map kind"))

        form = call.properties
        setup = msgspec.structs.replace(
            setup,
            openpbr=form.openpbr,
            projection=TextureProjection[form.projection],
            projection_blend=form.projection_blend,
            uv_map=form.uv_map,
            repeat=(form.repeat[0], form.repeat[1]),
            opacity_channel="Alpha" if form.opacity_channel == "Alpha" else "Color",
            displacement=DisplacementMap(scale=form.displacement_scale, midlevel=form.displacement_midlevel) if form.deform else None,
        )
        notes: tuple[ReportEntry, ...] = tuple(("INFO", f"{path.name} matches no map kind") for path in unmatched)
        with ExitStack() as rollback:
            return retained(
                option
                .of_optional(call.context.active_object)
                .to_result_with(lambda: Fault.of(Reason.ABSENT, call.context, member="active_object"))
                .bind(lambda item: material(setup, call.identity, Some(rollback)).bind(partial(_assigned, rollback, item)))
                .map(lambda _: Done(notes=notes)),
                rollback,
            )

    return Textured.from_paths(call.paths).bind(lambda found: assigned(*found))


__all__ = ["Clay", "DataPass", "Emissive", "Materials", "TextureImport", "Utility", "material", "referenced", "shaded", "stored", "texture_setup"]
