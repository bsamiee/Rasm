"""Controls of a rig: what an add-on stores of it on its empty, placing it anew, and making its reference image."""

from collections.abc import Callable, Generator, Iterator
from contextlib import contextmanager, ExitStack
from functools import partial
from typing import Annotated, Final, Literal

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq
from mathutils import Matrix
import msgspec
import numpy
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import Form
from rasm.addons.layout.items import Layout
from rasm.addons.layout.presets import PresetList
from rasm.addons.layout.properties import DataPath, Property
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declarations
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.addons.settings.definitions import reconciling
from rasm.addons.settings.presets import Preset
from rasm.datablocks.evaluation.depsgraph import evaluated_depsgraph
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.ids.scopes import active_object, descendants
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.image_data.color import working_space
from rasm.image_data.generated import GeneratedImage
from rasm.image_data.images import read_image
from rasm.image_data.settings import ImageSettings
from rasm.lighting_design.references.setups import DISTRIBUTIONS, fitted_lighting, GELS
from rasm.lighting_design.rigs.emitters import Light
from rasm.lighting_design.rigs.placement import Matched, Rig
from rasm.lighting_design.rigs.stated import read_rig, RIGS, StatedRig
from rasm.lights.emitters import eevee_omissions
from rasm.lights.placement import match_rig, place_rig, remove_rig, RIG_EMPTY, rig_frame, RIG_OWNERSHIPS, RigAxes, RigFocus, StandingRig
from rasm.rasters.color.processors import REC709_SCENE, space_processor
from rasm.rasters.files.buffers import applied
from rasm.rasters.sampling.noise import SEED_BOUND
from rasm.records.faults import combined, Fault, Outcome, present, Reason, typed
from rasm.records.hashes import content_hash
from rasm.records.history import Retention
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

REFERENCE_IMAGE: Final[Ownership[bpy.types.Image]] = Ownership(kind=bpy.types.Image, key="rig_reference", persistence=Persistence.USED)

# --- [TYPES] ----------------------------------------------------------------------------


class RigSetup(bpy.types.PropertyGroup):
    """Focus, axes, linking, and reference of one rig empty."""

    focus: Annotated[str, bpy.props.EnumProperty(name="Focus", description="Rig center", items=enum_items(RigFocus), default=RigFocus.BOUNDS)]
    bone: Annotated[str, bpy.props.StringProperty(name="Bone", description="Pose bone centering a bone focus")]
    axes: Annotated[str, bpy.props.EnumProperty(name="Axes", description="Azimuth and elevation axes", items=enum_items(RigAxes), default=RigAxes.CAMERA)]
    linked: Annotated[bool, bpy.props.BoolProperty(name="Target Alone", description="Lights reach target and descendants alone")]
    mirrored: Annotated[bool, bpy.props.BoolProperty(name="Mirrored", description="Lights stand on the other side of the target")]
    reference: Annotated[bpy.types.Image | None, bpy.props.PointerProperty(type=bpy.types.Image, name="Reference", description="Image a matched rig reads")]
    size: Annotated[int, bpy.props.IntProperty(name="Reference Width", min=1, default=256)]
    height: Annotated[int, bpy.props.IntProperty(name="Reference Height", description="Height in pixels, zero uses the width", min=0)]


class RigState(msgspec.Struct, frozen=True, kw_only=True):
    """Rig and the lighting its reference image shows."""

    rig: Rig | Matched = Rig()
    reference: StatedRig = RIGS["Softbox"]


class RigPick(bpy.types.PropertyGroup):
    """Catalog rig name, and whether the rig stands as stated or follows the reference image."""

    name: Annotated[str, bpy.props.EnumProperty(name="Rig", description="Catalog rig", items=enum_items((name, name, "") for name in RIGS))]
    follows: Annotated[bool, bpy.props.BoolProperty(name="Follow Reference", description="Lights stand where the reference image has its light, in its colors", options={"SKIP_SAVE"})]


class ReferencePhotograph(bpy.types.PropertyGroup):
    """Most lamps to find in a photograph."""

    lamps: Annotated[int, bpy.props.IntProperty(name="Lamps", description="Most lamps to find beside the even light", min=0, max=16, default=3)]


class ReferenceDraw(bpy.types.PropertyGroup):
    """Reference seed and color distribution."""

    distribution: Annotated[str, bpy.props.EnumProperty(name="Distribution", items=enum_items((name, name, "") for name in DISTRIBUTIONS))]
    seed: Annotated[int, bpy.props.IntProperty(name="Seed", min=0, max=SEED_BOUND)]


class GelPick(bpy.types.PropertyGroup):
    """Gel name for reference tint."""

    name: Annotated[str, bpy.props.EnumProperty(name="Gel", items=enum_items((name, name, "") for name in GELS))]


class LightRig(msgspec.Struct, frozen=True, kw_only=True):
    """Rig settings, placement commands and reference image controls."""

    retention: Callable[[Addon], Outcome[Retention]] | None = None

    @contextmanager
    def declarations(self, addon: Addon) -> Generator[Declarations]:
        """Register the rig controls and refresh lights when a reference image changes."""
        with addon.scheduler.deferred(refresh_rig) as deferred:

            def referenced(_: bpy.types.Scene, updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
                touched = frozenset(block.original for update in updates if (block := update.id) is not None)

                def placed(attached: Attached[RigSetup]) -> None:
                    seq.iter(lambda rig: deferred(IdReference.of(rig), addon))(rig for rig, _ in RIG_EMPTY.blocks(addon.manifest.id) if attached.struct(rig).reference in touched)

                return RIG_SETTINGS.bound(addon).map(placed)

            yield (RIG_SETTINGS, *RIG_OWNERSHIPS, REFERENCE_IMAGE, Handler(bpy.app.handlers.depsgraph_update_post, when_updated((bpy.types.Image,), referenced)), self.panel, self.references)

    @property
    def panel(self) -> Panel:
        """Buttons that choose, place and take away the rig of the active object, over how it stands."""
        return Panel(
            key="light_rig",
            items=(
                Layout.row(Button(rig_pick, text="Choose Rig..."), Button(OperatorCall(rig_pick, {"follows": True}), text="Follow Reference..."), align=True),
                Layout.row(Button(rig_place, text="Place"), Button(rig_remove, text="", icon="X"), align=True),
                Form(
                    RIG_SETTINGS,
                    host=DataPath(bpy.types.LayerObjects, "active"),
                    retention=self.retention,
                    controls={"reference": lambda member: Property(member, draw=lambda layout, owner, key, _addon: layout.template_ID_preview(owner, key, open="image.open"))},
                ),
            ),
            default_closed=True,
        )

    @property
    def references(self) -> Panel:
        """What a matched rig is lit after: a photograph or the light of a rig, tinted by a gel, and the lamps it comes to."""
        items = (
            Button(REFERENCE_SETUPS.menu(), text="Setups"),
            Button(rig_reference_photograph, text="Light of a Photograph..."),
            Button(rig_reference_draw, text="Random Light..."),
            Button(rig_reference_gel, text="Gel..."),
            Button(rig_reference_apply, text="Render Again"),
            Button(rig_arrange, text="Take Its Lamps"),
        )
        return Panel(key="rig_reference", title="Light by Reference", items=items, default_closed=True)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOOKUPS]


def rig_target(addon: Addon, item: bpy.types.Object) -> Outcome[bpy.types.Object]:
    """Resolve the object a rig follows, using the selected object for a new rig."""
    return RIG_EMPTY.tag(addon.manifest.id, item).map(lambda mark: typed(bpy.types.Object, f"{item!r}.target", mark.source)).default_value(Ok(item))


def active_rig(view_layer: bpy.types.ViewLayer, addon: Addon) -> Outcome[bpy.types.Object]:
    """Find the active rig or the one serving the current object."""
    return active_object(view_layer).map(
        lambda item: RIG_EMPTY.tag(addon.manifest.id, item).map(lambda _: item).or_else_with(lambda: RIG_EMPTY.find(addon.manifest.id, source=item)).default_value(item)
    )


def rig_store(addon: Addon) -> RecordProperty[RigState]:
    """Returns the property a rig keeps its settings in."""
    return RecordProperty.of(addon.manifest.id, "rig_state", msgspec.msgpack.Decoder(RigState))


def rig_state(addon: Addon, holder: bpy.types.Object) -> Outcome[RigState]:
    """Reads the settings a rig keeps, the default ones where it keeps none."""
    return rig_store(addon).read(holder).map(lambda found: found.default_with(RigState))


def stated_rig(state: RigState, reference: bpy.types.Image | None) -> Outcome[Rig]:
    """Returns the lamps a rig states, or those a matched rig takes from its reference image."""
    match state.rig, reference:
        case Rig() as stated, _:
            return Ok(stated)
        case Matched() as matched, bpy.types.Image():
            return match_rig(matched, reference)
        case _:
            return Error(Fault.of(Reason.ABSENT, "Matched rig", member="reference image"))


# --- [PLACEMENT]


def place_from_settings(target: bpy.types.Object, existing: Option[bpy.types.Object], context: bpy.types.Context, addon: Addon) -> Outcome[tuple[tuple[bpy.types.Object, Light], ...]]:
    """Places the rig a target's settings state, or changes an existing one, and takes it all back on failure. Returns each light with the lamp it stands for."""
    source, namespace = existing.default_value(target), addon.manifest.id

    def place(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, attached: Attached[RigSetup], state: RigState, /) -> Outcome[tuple[tuple[bpy.types.Object, Light], ...]]:
        setup, region = attached.struct(source), context.region_data if context.view_layer == layer else None
        members = (target, *descendants(target, layer))
        view = region.view_rotation if isinstance(region, bpy.types.RegionView3D) else None

        def frame(rig: Rig, depsgraph: bpy.types.Depsgraph) -> Outcome[tuple[Matrix, float]]:
            return rig_frame(depsgraph, members, target=target, focus=RigFocus(setup.focus), bone=setup.bone, axes=RigAxes(setup.axes), upright=rig.outdoors, view=view)

        def stand(rig: Rig, at: tuple[Matrix, float]) -> Outcome[StandingRig]:
            pose, radius = at
            return place_rig(scene, rig, namespace=namespace, target=target, radius=radius, pose=pose, receivers=members if setup.linked else None, center=existing.to_optional(), scope=rollback)

        def keep(standing: StandingRig) -> Outcome[tuple[bpy.types.Object, ...]]:
            if existing.is_some():
                return Ok(standing.lights)
            copied = Snapshot.capture(setup).bind(lambda values: values.apply(attached.struct(standing.center)).outcome)
            return copied.bind(lambda _: rig_store(addon).write(standing.center, state)).map(lambda _: standing.lights)

        def lit(rig: Rig, depsgraph: bpy.types.Depsgraph) -> Outcome[tuple[tuple[bpy.types.Object, Light], ...]]:
            return frame(rig, depsgraph).bind(partial(stand, rig)).bind(keep).map(lambda lights: tuple(zip(lights, rig.lights, strict=True)))

        return combined(stated_rig(state, setup.reference).map(lambda rig: rig.turned(0.0, side=-1 if setup.mirrored else 1)), evaluated_depsgraph(layer)).bind(lit)

    with ExitStack() as rollback:
        return commit(combined(context_member(context, bpy.types.Scene), context_member(context, bpy.types.ViewLayer), RIG_SETTINGS.bound(addon), rig_state(addon, source)).bind(place), rollback)


def refresh_rig(rig: IdReference[bpy.types.Object], addon: Addon) -> Outcome[Option[str]]:
    """Rebuild an existing rig in a view layer that contains its target."""
    context = bpy.context

    def placed(empty: bpy.types.Object, target: bpy.types.Object, /) -> Outcome[Option[str]]:
        required = {empty, target}
        scene, layer = context.scene, context.view_layer
        current = (scene, layer) if scene is not None and layer is not None and layer.id_data == scene and required.issubset(layer.objects) else None
        selected = current or next(((owner, view) for owner in empty.users_scene for view in owner.view_layers if required.issubset(view.objects)), None)
        if selected is None:
            return Error(Fault.of(Reason.ABSENT, empty, member="view layer containing rig and target"))
        owner, view = selected
        with context.temp_override(scene=owner, view_layer=view):
            return place_from_settings(target, Some(empty), context, addon).map(lambda _: NOTHING)

    return rig.resolve().bind(lambda empty: RIG_EMPTY.tag(addon.manifest.id, empty).map(lambda _: rig_target(addon, empty).bind(partial(placed, empty))).default_value(Ok(NOTHING)))


# --- [UPDATES]


def change_rig(addon: Addon, context: bpy.types.Context, change: Callable[[bpy.types.Object, RigSetup, RigState], Outcome[RigState]]) -> Outcome[Finished]:
    """Writes the state a change derives from the resolved rig's setup and state."""
    found = context_member(context, bpy.types.ViewLayer).bind(lambda layer: active_rig(layer, addon))
    changed = found.bind(lambda rig: combined(RIG_SETTINGS.read(addon, rig), rig_state(addon, rig)).bind(partial(change, rig)).bind(lambda state: rig_store(addon).write(rig, state)))
    return changed.map(lambda _: Finished())


def write_reference(addon: Addon, context: bpy.types.Context, lighting: Callable[[RigSetup, RigState], Outcome[StatedRig]]) -> Outcome[Finished]:
    """Renders the light of a rig into the resolved rig's owned reference image, removing unused ones, and keeps it in the rig's state."""

    def rendered(holder: bpy.types.Object, setup: RigSetup, state: RigState, recipe: StatedRig, space: str) -> Outcome[RigState]:
        config, height = PyOpenColorIO.GetCurrentConfig(), setup.height or setup.size
        return (
            GeneratedImage(
                ownership=REFERENCE_IMAGE,
                content=content_hash(RigState, recipe, arrays=(numpy.asarray((setup.size, height), dtype=numpy.int64),)),
                name=f"{holder.name} Reference",
                pixels=lambda: combined(space_processor(config, REC709_SCENE, space), recipe.picture.plane(setup.size, height=height)).map(lambda cpu, light: Some(applied(cpu, light))),
                settings=ImageSettings(colorspace=space, use_view_as_render=True),
            )
            .acquire(addon.manifest.id, source=holder)
            .bind(lambda image: write(setup, {"reference": image.to_optional()}))
            .bind(lambda _: REFERENCE_IMAGE.remove(addon.manifest.id, unused=True))
            .map(lambda _: msgspec.structs.replace(state, reference=recipe))
        )

    def chosen(holder: bpy.types.Object, setup: RigSetup, state: RigState) -> Outcome[RigState]:
        return combined(lighting(setup, state), working_space().space_name(PyOpenColorIO.GetCurrentConfig())).bind(lambda recipe, space: rendered(holder, setup, state, recipe, space))

    return change_rig(addon, context, chosen)


def read_photograph(image: bpy.types.Image | None, lamps: int) -> Outcome[StatedRig]:
    """Finds the rig with the light of the picture a rig reads."""
    read = present("Rig", "reference image", image).bind(lambda held: read_image(held, PyOpenColorIO.GetCurrentConfig(), working=REC709_SCENE))
    return read.bind(lambda file: fitted_lighting(file.rgba(), lamps=lamps)).map(StatedRig.of)


def active_reference(addon: Addon, context: bpy.types.Context) -> Outcome[StatedRig]:
    """Reads the rig whose light the reference of the resolved rig shows."""
    return context_member(context, bpy.types.ViewLayer).bind(lambda layer: active_rig(layer, addon)).bind(lambda rig: rig_state(addon, rig)).map(lambda state: state.reference)


# --- [COMMANDS]


@Operator.of()
def rig_place(call: Call) -> Outcome[Finished]:
    """Places the rig about the active object, or about the target of the active rig empty. A rig whose settings can't be read starts from the default ones."""

    def lacking(lights: tuple[tuple[bpy.types.Object, Light], ...]) -> Iterator[tuple[Literal["WARNING"], str]]:
        """Tells what EEVEE leaves out of each light where the scene renders with it."""
        shown = lights if call.context.scene is not None and call.context.scene.render.engine == "BLENDER_EEVEE" else ()
        return (("WARNING", f"EEVEE shows {item.name} without its {' and '.join(parts)}") for item, lamp in shown if (parts := eevee_omissions(lamp)))

    def placed(target: bpy.types.Object) -> Outcome[Finished]:
        existing = RIG_EMPTY.find(call.addon.manifest.id, source=target)
        store, holder = rig_store(call.addon), existing.default_value(target)
        readable = store.read(holder).is_ok()
        notes = () if readable else (("WARNING", "The settings of the rig could not be read, so it starts from the default ones"),)
        return (
            (Ok(None) if readable else store.write(holder, RigState()))
            .bind(lambda _: place_from_settings(target, existing, call.context, call.addon))
            .map(lambda lights: Finished(reports=(("INFO", f"Placed {len(lights)} lights"), *notes, *lacking(lights))))
        )

    return context_member(call.context, bpy.types.ViewLayer).bind(active_object).bind(lambda item: rig_target(call.addon, item)).bind(placed)


@Operator.of(RigPick, invoke=Popup.search(), primary="name")
def rig_pick(call: Call[RigPick]) -> Outcome[Finished]:
    """Sets the resolved rig from the catalog."""
    chosen = (Matched if call.properties.follows else Rig).of(RIGS[call.properties.name])
    return change_rig(call.addon, call.context, lambda _rig, _setup, state: Ok(msgspec.structs.replace(state, rig=chosen)))


@Operator.of()
def rig_arrange(call: Call) -> Outcome[Finished]:
    """Replaces the resolved rig's match to its reference with the lamps the match gives."""
    return change_rig(call.addon, call.context, lambda _rig, setup, state: stated_rig(state, setup.reference).map(lambda rig: msgspec.structs.replace(state, rig=rig)))


@Operator.of()
def rig_remove(call: Call) -> Outcome[Finished]:
    """Removes the resolved rig's lights, empty, and collection."""
    namespace = call.addon.manifest.id
    found = context_member(call.context, bpy.types.ViewLayer).bind(lambda layer: active_rig(layer, call.addon))
    owned = found.filter_with(lambda rig: RIG_EMPTY.tag(namespace, rig).is_some(), lambda rig: Fault.of(Reason.ABSENT, rig, member=RIG_EMPTY.key))
    removed = combined(owned, context_member(call.context, bpy.types.Scene)).bind(lambda rig, scene: remove_rig(scene, namespace=namespace, center=rig))
    purged = removed.bind(lambda count: REFERENCE_IMAGE.remove(namespace, unused=True).map(lambda more: count + more))
    return purged.map(lambda count: Finished(reports=(("INFO", f"Removed {count} rig data-blocks"),)))


@Operator.of(ReferencePhotograph, invoke=Popup.properties())
def rig_reference_photograph(call: Call[ReferencePhotograph]) -> Outcome[Finished]:
    """Makes a setup with the light of the rig's reference image and renders it in place of that image."""
    return write_reference(call.addon, call.context, lambda setup, _state: read_photograph(setup.reference, call.properties.lamps))


@Operator.of(ReferenceDraw, invoke=Popup.properties())
def rig_reference_draw(call: Call[ReferenceDraw]) -> Outcome[Finished]:
    """Draws a seeded reference as the matched rig image."""
    return write_reference(call.addon, call.context, lambda _setup, _state: Ok(StatedRig.of(DISTRIBUTIONS[call.properties.distribution].drawn(call.properties.seed))))


@Operator.of(GelPick, invoke=Popup.search(), primary="name")
def rig_reference_gel(call: Call[GelPick]) -> Outcome[Finished]:
    """Puts a catalog gel before the sky of the reference."""

    def tinted(_setup: RigSetup, state: RigState) -> Outcome[StatedRig]:
        return Ok(msgspec.structs.replace(state.reference, sky=msgspec.structs.replace(state.reference.sky, gel=GELS[call.properties.name], temperature=0.0)))

    return write_reference(call.addon, call.context, tinted)


@Operator.of()
def rig_reference_apply(call: Call) -> Outcome[Finished]:
    """Renders the edited reference as the matched rig image."""
    return write_reference(call.addon, call.context, lambda _setup, state: Ok(state.reference))


# --- [COMPOSITION] ----------------------------------------------------------------------

RIG_SETTINGS: Final[Attachment[RigSetup]] = Attachment(key="rig", form=RigSetup, owner=bpy.types.Object, update=reconciling(bpy.types.Object, refresh_rig))

REFERENCE_SETUPS: Final = PresetList(
    preset=Preset(key="reference_lighting", decoder=lambda path: read_rig(path).map(lambda named: named[1]), stock=RIGS),
    current=active_reference,
    apply=lambda addon, context, lighting: write_reference(addon, context, lambda _setup, _state: Ok(lighting)),
)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["REFERENCE_IMAGE", "REFERENCE_SETUPS", "RIG_SETTINGS", "LightRig", "RigState", "rig_state"]
