"""Place a light rig around a target and track its Blender data-blocks."""

from contextlib import ExitStack
from functools import partial
from typing import Final

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from mathutils import Matrix
import msgspec
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.forms import reconciling
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.datablocks.ids.blocks import released, retained
from rasm.datablocks.ids.ownership import Ownership, Saved
from rasm.datablocks.ids.references import Handle, IdName
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.edits import assigned
from rasm.datablocks.rna.paths import rooted
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import Stored
from rasm.image_data.pixels.conversion import lighting
from rasm.lighting.references.images import ReferenceImage
from rasm.lighting.rigs.layouts import Arranged, Matched
from rasm.lighting.rigs.placement import Background, PlacedLight, PlacedRig, Rig
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason, typed
from rasm.records.names import label
from rasm.scene_editing.lights.groups import light_group
from rasm.scene_editing.lights.linking import linked, RECEIVERS
from rasm.scene_editing.lights.photometry import emitted, ies_reconciled
from rasm.scene_editing.lights.rig_placement import rig_frame, RigSetup
from rasm.scene_editing.objects.collections import created
from rasm.scene_editing.objects.creation import owned_object, spawned
from rasm.scene_editing.objects.selection import active_object, descendants
from rasm.scene_editing.objects.state import ObjectState, StackEntry
from rasm.scene_editing.worlds.backdrops import BackdropSource
from rasm.scene_editing.worlds.environment import reverted, swapped

# --- [VALUES] ---------------------------------------------------------------------------

LIGHT_TYPE: Final = Descriptor(root=bpy.types.Light, prop=bpy.types.Light.bl_rna.properties["type"])
RIG_EMPTY: Final[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="rig", saved=Saved.USED)
RIG_LIGHTS: Final[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="rig_light", saved=Saved.USED)
LIGHT_DATA: Final[Ownership[bpy.types.Light]] = Ownership(kind=bpy.types.Light, key="rig", saved=Saved.USED, single=False)
RIG_COLLECTION: Final[Ownership[bpy.types.Collection]] = Ownership(kind=bpy.types.Collection, key="rig", saved=Saved.USED)
RIG_WORLD: Final[Ownership[bpy.types.World]] = Ownership(kind=bpy.types.World, key="rig", saved=Saved.USED)
REFERENCE_IMAGE: Final[Ownership[bpy.types.Image]] = Ownership(kind=bpy.types.Image, key="rig_reference", saved=Saved.USED)

# --- [TYPES] ----------------------------------------------------------------------------


class RigState(msgspec.Struct, frozen=True, kw_only=True):
    """Light arrangement and reference image stored on the rig's empty."""

    rig: Rig = Rig(layout=Arranged())
    recipe: ReferenceImage = ReferenceImage()


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOOKUPS]


def rig_target(identity: Identity, item: bpy.types.Object) -> Outcome[bpy.types.Object]:
    """Resolve the object a rig follows, using the selected object for a new rig."""
    return (
        RIG_EMPTY
        .marked(identity.manifest.id, item)
        .map(lambda mark: mark.of.map(partial(typed, bpy.types.Object, f"{item!r}.target")).default_with(lambda: Error(Fault.of(Reason.ABSENT, item, member="target"))))
        .default_value(Ok(item))
    )


def active_rig(view_layer: bpy.types.ViewLayer, identity: Identity) -> Outcome[bpy.types.Object]:
    """Find the active rig or the one serving the current object."""
    return active_object(view_layer).map(
        lambda item: RIG_EMPTY.marked(identity.manifest.id, item).map(lambda _: item).or_else_with(lambda: RIG_EMPTY.found(identity.manifest.id, of=Some(item))).default_value(item)
    )


def rig_state(identity: Identity, holder: bpy.types.Object) -> Outcome[tuple[Stored[RigState], RigState]]:
    """Read the rig's settings or initialize its defaults."""
    store = Stored.keyed(identity.manifest.id, "rig_state", msgspec.msgpack.Decoder(RigState))
    return store.read(holder).map(lambda found: (store, found.default_with(RigState)))


# --- [PLACEMENT]


def place_rig(target: bpy.types.Object, existing: Option[bpy.types.Object], context: bpy.types.Context, identity: Identity) -> Outcome[tuple[bpy.types.Object, ...]]:
    """Place a new rig or update an existing one, undoing object and world changes on failure."""
    source, name = existing.default_value(target), f"{target.name} Rig"

    def placing(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, attached: Attached[RigSetup], held: tuple[Stored[RigState], RigState], /) -> Outcome[tuple[bpy.types.Object, ...]]:
        store, state = held
        setup, config = attached.struct(source), PyOpenColorIO.GetCurrentConfig()
        members = (target, *descendants(target, layer))

        def copied(rig: bpy.types.Object) -> Outcome[bpy.types.Object]:
            return Snapshot.capture(setup).bind(lambda values: values.apply(attached.struct(rig)).outcome).bind(lambda _: store.write(rig, state)).map(lambda _: rig)

        def built(frame: tuple[Matrix, float], placed: PlacedRig, /) -> Outcome[tuple[bpy.types.Object, ...]]:
            pose, radius = frame
            rig_state = ObjectState(
                values=Some(Snapshot.of(bpy.types.Object, {("empty_display_type",): "SPHERE", ("empty_display_size",): radius})),
                placement=Some(pose),
                constraints=Some({"Follow": StackEntry(kind="CHILD_OF", values=Some(Snapshot.of(bpy.types.ChildOfConstraint, {("target",): IdName.of(target), ("set_inverse_pending",): True})))}),
            )

            def installed(lights: tuple[tuple[PlacedLight, float], ...], home: bpy.types.Collection) -> Outcome[tuple[bpy.types.Object, ...]]:
                rig = existing.map(Ok).default_with(lambda: RIG_EMPTY.made(identity.manifest.id, lambda: spawned(name, None, home), of=Some(target), filled=copied, scope=Some(rollback)))
                return rig.bind(
                    lambda empty: rig_state.apply(empty).bind(
                        lambda _: place_lights(empty, home, target, scene, lights, placed.background, identity, rollback, receivers=members if setup.linked else None)
                    )
                )

            return accumulated(placement.power.map(lambda power: (placement, power)) for placement in placed.lights).bind(
                lambda lights: RIG_COLLECTION.made(identity.manifest.id, lambda: created(Some(scene.collection), name), of=Some(target), scope=Some(rollback)).bind(partial(installed, lights))
            )

        def planned(frame: tuple[Matrix, float]) -> Outcome[tuple[bpy.types.Object, ...]]:
            reference = lighting(setup.reference, config) if isinstance(state.rig.layout, Matched) else Ok(NOTHING)
            return reference.bind(lambda measurement: state.rig.placements(config, frame[1], measurement)).bind(
                lambda placed: placed.to_result_with(lambda: Fault.of(Reason.ABSENT, setup, member="reference")).bind(partial(built, frame))
            )

        return rig_frame(scene, layer, context, target, members, setup).bind(planned)

    with ExitStack() as rollback:
        return retained(combined(rooted(bpy.types.Scene, context), rooted(bpy.types.ViewLayer, context), RIG_SETTINGS.bound(identity), rig_state(identity, source)).bind(placing), rollback)


def place_lights(
    rig: bpy.types.Object,
    home: bpy.types.Collection,
    target: bpy.types.Object,
    scene: bpy.types.Scene,
    lights: tuple[tuple[PlacedLight, float], ...],
    background: Option[Background],
    identity: Identity,
    rollback: ExitStack,
    /,
    *,
    receivers: tuple[bpy.types.Object, ...] | None,
) -> Outcome[tuple[bpy.types.Object, ...]]:
    aim = Snapshot.of(bpy.types.TrackToConstraint, {("target",): IdName.of(rig), ("track_axis",): "TRACK_NEGATIVE_Z", ("up_axis",): "UP_Y"})
    parent, origin, scope = Some(Handle.of(rig)), Some(rig), Some(rollback)
    count = len(lights)
    stale = tuple(block for block, mark in RIG_LIGHTS.held(identity.manifest.id) if mark.of == origin and mark.slot.filter(lambda slot: slot < count).is_none())

    def light_links(item: bpy.types.Object) -> Outcome[None]:
        if receivers is not None:
            return linked(item, RECEIVERS, receivers, target, identity, replace=True, scope=scope).map(lambda _: None)
        slot = item.light_linking
        return RECEIVERS.write(slot, None).map(lambda prior: prior.map(lambda before: rollback.callback(setattr, slot, RECEIVERS.prop.identifier, before))).map(lambda _: None)

    def installed(slot: int, placement: PlacedLight, power: float) -> Outcome[bpy.types.Object]:
        kind, values = emitted(placement, power)
        name = f"{target.name} {label(placement.light.role.name.lower())}"

        def configured(pair: tuple[bpy.types.Object, bpy.types.Light]) -> Outcome[bpy.types.Object]:
            item, data = pair
            state = ObjectState(
                parent=parent,
                values=Some(Snapshot.of(bpy.types.Object, {("lightgroup",): light_group(item.name)})),
                placement=Some(Matrix.Translation(placement.location)),
                constraints=Some({"Aim": StackEntry(kind="TRACK_TO", values=Some(aim))}),
            )
            return (
                LIGHT_TYPE
                .write(data, kind)
                .bind(lambda _: state.apply(item))
                .bind(lambda _: assigned(data.type_recast(), values))
                .bind(lambda _: ies_reconciled(data, placement.light.ies_profile, identity))
                .bind(lambda _: light_links(item))
                .map(lambda _: item)
            )

        return owned_object((RIG_LIGHTS, LIGHT_DATA), name, partial(bpy.data.lights.new, name, kind), home, identity.manifest.id, of=origin, slot=Some(slot), scope=scope).bind(configured)

    def backed(items: tuple[bpy.types.Object, ...]) -> Outcome[tuple[bpy.types.Object, ...]]:
        return (
            background
            .map(
                lambda background: swapped(
                    RIG_WORLD, {("lighting", "source"): BackdropSource.COLOR.name, ("lighting", "color"): background.color, ("lighting", "strength"): background.strength}, scene, identity, scope
                ).map(lambda _: None)
            )
            .default_with(lambda: reverted(RIG_WORLD, scene, identity).map(lambda _: None))
            .bind(lambda _: released(stale))
            .bind(lambda _: LIGHT_DATA.removed(identity.manifest.id))
            .map(lambda _: items)
        )

    return accumulated(installed(slot, placement, power) for slot, (placement, power) in enumerate(lights)).bind(backed)


def refresh_rig(rig: Handle[bpy.types.Object], identity: Identity) -> Outcome[Option[str]]:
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
            return place_rig(target, Some(empty), context, identity).map(lambda _: NOTHING)

    return rig.resolve().bind(lambda empty: RIG_EMPTY.marked(identity.manifest.id, empty).map(lambda _: rig_target(identity, empty).bind(partial(placed, empty))).default_value(Ok(NOTHING)))


# --- [COMPOSITION] ----------------------------------------------------------------------

RIG_SETTINGS: Final[Attachment[RigSetup]] = Attachment(key="rig", form=RigSetup, owner=bpy.types.Object, changed=Some(partial(reconciling, bpy.types.Object, refresh_rig)))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RIG_SETTINGS", "RigState", "active_rig", "place_rig", "refresh_rig", "rig_state", "rig_target"]
