"""What an add-on stores of a rig on its empty, and the rig placed anew from it."""

from contextlib import ExitStack
from functools import partial
from typing import Annotated, Final

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from mathutils import Matrix
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.addons.settings.forms import reconciling
from rasm.datablocks.evaluation.depsgraph import evaluated_depsgraph
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.objects.selection import active_object, descendants
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.lighting_design.references.presets import REFERENCES
from rasm.lighting_design.references.setups import ReferenceLighting
from rasm.lighting_design.rigs.layouts import Matched
from rasm.lighting_design.rigs.placement import Rig
from rasm.lights.matching import match_rig
from rasm.lights.placement import place_rig, RIG_EMPTY, rig_frame, RigAxes, RigFocus, StandingRig
from rasm.records.faults import combined, Fault, Outcome, Reason, typed
from rasm.records.transactions import commit

# --- [TYPES] ----------------------------------------------------------------------------


class RigSetup(bpy.types.PropertyGroup):
    """Focus, axes, linking, and reference of one rig empty."""

    focus: Annotated[str, bpy.props.EnumProperty(name="Focus", description="Rig center", items=enum_items(RigFocus), default=RigFocus.BOUNDS)]
    bone: Annotated[str, bpy.props.StringProperty(name="Bone", description="Pose bone centering a bone focus")]
    axes: Annotated[str, bpy.props.EnumProperty(name="Axes", description="Azimuth and elevation axes", items=enum_items(RigAxes), default=RigAxes.CAMERA)]
    linked: Annotated[bool, bpy.props.BoolProperty(name="Target Alone", description="Lights reach target and descendants alone")]
    reference: Annotated[bpy.types.Image | None, bpy.props.PointerProperty(type=bpy.types.Image, name="Reference", description="Image a matched rig reads")]
    size: Annotated[int, bpy.props.IntProperty(name="Reference Width", min=1, default=256)]
    height: Annotated[int, bpy.props.IntProperty(name="Reference Height", description="Height in pixels, zero uses the width", min=0)]


class RigState(msgspec.Struct, frozen=True, kw_only=True):
    """Rig and the lighting its reference image shows."""

    rig: Rig | Matched = Rig()
    reference: ReferenceLighting = REFERENCES["Softbox"][1]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOOKUPS]


def rig_target(addon: Addon, item: bpy.types.Object) -> Outcome[bpy.types.Object]:
    """Resolve the object a rig follows, using the selected object for a new rig."""
    return (
        RIG_EMPTY
        .tag(addon.manifest.id, item)
        .map(lambda mark: mark.source.map(partial(typed, bpy.types.Object, f"{item!r}.target")).default_with(lambda: Error(Fault.of(Reason.ABSENT, item, member="target"))))
        .default_value(Ok(item))
    )


def active_rig(view_layer: bpy.types.ViewLayer, addon: Addon) -> Outcome[bpy.types.Object]:
    """Find the active rig or the one serving the current object."""
    return active_object(view_layer).map(
        lambda item: RIG_EMPTY.tag(addon.manifest.id, item).map(lambda _: item).or_else_with(lambda: RIG_EMPTY.find(addon.manifest.id, source=Some(item))).default_value(item)
    )


def rig_store(addon: Addon) -> RecordProperty[RigState]:
    """Returns the property a rig keeps its settings in."""
    return RecordProperty.of(addon.manifest.id, "rig_state", msgspec.msgpack.Decoder(RigState))


def rig_state(addon: Addon, holder: bpy.types.Object) -> Outcome[tuple[RecordProperty[RigState], RigState]]:
    """Read the rig's settings or initialize its defaults."""
    store = rig_store(addon)
    return store.read(holder).map(lambda found: (store, found.default_with(RigState)))


def keep_or_reset(addon: Addon, holder: bpy.types.Object) -> Outcome[bool]:
    """Gives a rig the default settings where its own can't be read, and returns whether it kept its own."""
    store = rig_store(addon)
    return store.read(holder).map(lambda _: True).or_else_with(lambda _: store.write(holder, RigState()).map(lambda _: False))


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


def place_from_settings(target: bpy.types.Object, existing: Option[bpy.types.Object], context: bpy.types.Context, addon: Addon) -> Outcome[tuple[bpy.types.Object, ...]]:
    """Places the rig a target's settings state, or changes an existing one, and takes it all back on failure."""
    source, namespace = existing.default_value(target), addon.manifest.id

    def place(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, attached: Attached[RigSetup], held: tuple[RecordProperty[RigState], RigState], /) -> Outcome[tuple[bpy.types.Object, ...]]:
        store, state = held
        setup, region = attached.struct(source), context.region_data if context.view_layer == layer else None
        members = (target, *descendants(target, layer))
        view = region.view_rotation if isinstance(region, bpy.types.RegionView3D) else None

        def frame(depsgraph: bpy.types.Depsgraph) -> Outcome[tuple[Matrix, float]]:
            return rig_frame(depsgraph, members, target=target, focus=RigFocus(setup.focus), bone=setup.bone, axes=RigAxes(setup.axes), view=view)

        def stand(rig: Rig, at: tuple[Matrix, float]) -> Outcome[StandingRig]:
            pose, reach = at
            return place_rig(scene, rig, namespace=namespace, target=target, reach=reach, pose=pose, receivers=members if setup.linked else None, center=existing.to_optional(), scope=Some(rollback))

        def keep(standing: StandingRig) -> Outcome[tuple[bpy.types.Object, ...]]:
            if existing.is_some():
                return Ok(standing.lights)
            return (
                Snapshot.capture(setup).bind(lambda values: values.apply(attached.struct(standing.center)).outcome).bind(lambda _: store.write(standing.center, state)).map(lambda _: standing.lights)
            )

        return combined(stated_rig(state, setup.reference), evaluated_depsgraph(layer).bind(frame)).bind(stand).bind(keep)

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


# --- [COMPOSITION] ----------------------------------------------------------------------

RIG_SETTINGS: Final[Attachment[RigSetup]] = Attachment(key="rig", form=RigSetup, owner=bpy.types.Object, update=reconciling(bpy.types.Object, refresh_rig))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RIG_SETTINGS", "RigSetup", "RigState", "active_rig", "keep_or_reset", "place_from_settings", "refresh_rig", "rig_state", "rig_target", "stated_rig"]
