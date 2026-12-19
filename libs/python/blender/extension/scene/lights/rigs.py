"""Light rig feature: native Blender 5.4 physical light controls, IES shader nodes, target placement, reference images, and operators."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from functools import partial
from typing import Annotated, ClassVar, Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from mathutils import Matrix
import msgspec
import numpy
import PyOpenColorIO

from rasm.imaging.analysis.lighting import LightingReading
from rasm.imaging.sampling.tiles import SEED_BOUND
from rasm.records.faults import accumulated, Fault, joined, Outcome, paired, Reason, typed
from rasm.records.fields import label, Retention
from rasm.records.stores import content_hash
from rasm.rendering.lighting.references import Gel, ReferenceDistribution, ReferenceImage, REFERENCES
from rasm.rendering.lighting.rigs import Arranged, PlacedLight, PlacedRig, Rig, RIGS

from ...commands.invocations import Popup
from ...commands.native import called
from ...commands.operators import Call, Done, Empty, Operator
from ...data.ids.images import Tag
from ...data.ids.ownership import Mark, Ownership, released, retained, Saved
from ...data.ids.references import Handle, IdName
from ...data.lifecycle.events import updated
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions, DepsgraphHandler
from ...data.rna.descriptors import Descriptor, written
from ...data.rna.enums import choices, enum_choices
from ...data.rna.paths import rooted
from ...data.rna.properties import reconciling
from ...data.rna.snapshots import assigned, Snapshot
from ...nodes.images import Generated
from ...render.color.buffers import lighting
from ...settings.attachments import Attached, Attachment
from ...settings.storage import Stored
from ...ui.layout.members import Member
from ...ui.layout.rows import OperatorButton, Property
from ...ui.layout.sections import Section
from ...ui.layout.stores import Store
from ..collections import created
from ..objects import active_object, descendants, ObjectState, owned_object, spawned, StackEntry
from ..worlds import BackdropSource, reverted, swapped
from .groups import light_group
from .linking import LINK_STATE, linked, RECEIVERS
from .photometry import emitted, ies_reconciled
from .rig_placement import rig_frame, RigSetup

# --- [CONSTANTS] ------------------------------------------------------------------------

LIGHT_TYPE: Final = Descriptor(root=bpy.types.Light, prop=bpy.types.Light.bl_rna.properties["type"])

# --- [MODELS] ---------------------------------------------------------------------------


class RigState(msgspec.Struct, frozen=True, kw_only=True):
    """Rig and reference recipe one rig empty stores beside its setup."""

    rig: Rig = Rig(layout=Arranged())
    recipe: ReferenceImage = ReferenceImage()


class RigPick(bpy.types.PropertyGroup):
    """Catalog rig name."""

    name: Annotated[str, bpy.props.EnumProperty(name="Rig", description="Catalog rig", items=choices((name, name, "") for name in RIGS))]


class ReferencePick(bpy.types.PropertyGroup):
    """Reference recipe name from catalog."""

    name: Annotated[str, bpy.props.EnumProperty(name="Reference", items=choices((name, name, label(family.name.lower())) for name, (family, _) in REFERENCES.items()))]


class ReferenceDraw(bpy.types.PropertyGroup):
    """Reference seed and color distribution."""

    distribution: Annotated[str, bpy.props.EnumProperty(name="Distribution", items=enum_choices(ReferenceDistribution), default=ReferenceDistribution.BALANCED.name)]
    seed: Annotated[int, bpy.props.IntProperty(name="Seed", min=0, max=SEED_BOUND)]


class GelPick(bpy.types.PropertyGroup):
    """Gel name for reference tint."""

    name: Annotated[str, bpy.props.EnumProperty(name="Gel", items=enum_choices(Gel))]


class LightRig(msgspec.Struct, frozen=True, kw_only=True):
    """Rig setup attachment with owned empty, lights, collection, world, and reference image, and the rig and reference sections."""

    retention: Option[Callable[[Identity], Outcome[Retention]]] = NOTHING

    @staticmethod
    def replaced(rig: Handle[bpy.types.Object], identity: Identity) -> Outcome[Option[str]]:
        """Places rig again from stored setup.

        Args:
            rig: Handle of rig empty.
            identity: Identity binding attachment and marking owned data.

        Returns:
            `Nothing` naming no undo step, or `absent`, `unregistered`, `unreadable`, and `rigged` faults.
        """
        context = bpy.context

        def placed(empty: bpy.types.Object, target: bpy.types.Object, /) -> Outcome[Option[str]]:
            current = context.scene, context.view_layer
            layers = tuple((scene, layer) for scene in empty.users_scene for layer in scene.view_layers if empty in layer.objects.values() and target in layer.objects.values())
            selected = current if current in layers else next(iter(layers), None)

            def rebuilt(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, /) -> Outcome[Option[str]]:
                with context.temp_override(scene=scene, view_layer=layer):
                    return rigged(target, Some(empty), context, identity).map(lambda _: NOTHING)

            return option.of_optional(selected).to_result_with(lambda: Fault.of(Reason.ABSENT, empty, member="view layer containing rig and target")).bind(lambda pair: rebuilt(*pair))

        return rig.resolve().bind(lambda empty: LightRig.empty.marked(identity, empty).map(lambda _: served(identity, empty).bind(partial(placed, empty))).default_value(Ok(NOTHING)))

    setup: ClassVar[Attachment[RigSetup]] = Attachment(key="rig", form=RigSetup, owner=bpy.types.Object, changed=Some(partial(reconciling, bpy.types.Object, replaced)))
    empty: ClassVar[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="rig", saved=Saved.USED)
    lights: ClassVar[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="rig_light", saved=Saved.USED)
    data: ClassVar[Ownership[bpy.types.Light]] = Ownership(kind=bpy.types.Light, key="rig", saved=Saved.USED, single=False)
    collection: ClassVar[Ownership[bpy.types.Collection]] = Ownership(kind=bpy.types.Collection, key="rig", saved=Saved.USED)
    world: ClassVar[Ownership[bpy.types.World]] = Ownership(kind=bpy.types.World, key="rig", saved=Saved.USED)
    reference: ClassVar[Ownership[bpy.types.Image]] = Ownership(kind=bpy.types.Image, key="rig_reference", saved=Saved.USED)

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Acquisitions]:
        """Yields attachment, ownerships, the handler placing rigs again when their reference image changes, and both sections.

        Args:
            identity: Identity of extension registering row.

        Yields:
            Declarations held until extension unregisters.
        """
        with identity.scheduler.deferred(LightRig.replaced) as deferred:

            def referenced(_: bpy.types.Scene, updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
                touched = frozenset(block.original for update in updates if (block := update.id) is not None)

                def placed(attached: Attached[RigSetup]) -> None:
                    seq.iter(lambda rig: deferred(Handle.of(rig), identity))(rig for rig, _ in LightRig.empty.held(identity) if attached.struct(rig).reference in touched)

                return LightRig.setup.bound(identity).map(placed)

            yield (
                LightRig.setup,
                LightRig.empty,
                LightRig.lights,
                LightRig.data,
                LightRig.collection,
                LightRig.world,
                LightRig.reference,
                DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=partial(updated, (bpy.types.Image,), referenced)),
                self.section(),
                self.references(),
            )

    def section(self) -> Section:
        """Returns active rig setup with the place, pick, arrange, and remove buttons in its header."""
        return Section(
            key="light_rig",
            header=tuple(OperatorButton(target=command) for command in (rig_place, rig_pick, rig_arrange, rig_remove)),
            store=Some(
                Store(
                    attachment=LightRig.setup,
                    host=Some(Member(root=bpy.types.LayerObjects, path=("active",))),
                    retention=self.retention,
                    fields={"reference": lambda member: Property(target=member, control=lambda layout, owner, key: layout.template_ID_preview(owner, key, open="image.open"))},
                )
            ),
        )

    @staticmethod
    def references() -> Section:
        """Returns the reference pick, draw, gel, and apply buttons."""
        commands = (rig_reference_pick, rig_reference_draw, rig_reference_gel, rig_reference_apply)
        return Section(key="rig_reference", rows=tuple(OperatorButton(target=command) for command in commands))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RIGS]


def served(identity: Identity, item: bpy.types.Object) -> Outcome[bpy.types.Object]:
    """Returns rig empty target, or item when it is no rig empty."""
    return (
        LightRig.empty
        .marked(identity, item)
        .map(lambda mark: mark.of.map(partial(typed, bpy.types.Object, f"{item!r}.target")).default_with(lambda: Error(Fault.of(Reason.ABSENT, item, member="target"))))
        .default_value(Ok(item))
    )


def resolved(view_layer: bpy.types.ViewLayer, identity: Identity) -> Outcome[bpy.types.Object]:
    """Returns the object holding the rig state every rig command reads: the active rig empty, else the rig empty serving the active object, else the active object."""
    return active_object(view_layer).map(lambda item: LightRig.empty.marked(identity, item).map(lambda _: item).or_else_with(lambda: LightRig.empty.found(identity, of=Some(item))).default_value(item))


def states(identity: Identity, holder: bpy.types.Object) -> Outcome[tuple[Stored[RigState], RigState]]:
    """Returns the rig state store and the state holder keeps, defaults while it holds none."""
    store = Stored.keyed(identity, "rig_state", msgspec.msgpack.Decoder(RigState))
    return store.read(holder).map(lambda found: (store, found.default_with(RigState)))


def restated[T: bpy.types.PropertyGroup](call: Call[T], change: Callable[[bpy.types.Object, RigSetup, RigState], Outcome[RigState]]) -> Outcome[Done]:
    """Writes the state a change derives from the resolved rig's setup and state."""
    return (
        rooted(bpy.types.ViewLayer, call.context)
        .bind(lambda layer: resolved(layer, call.identity))
        .bind(lambda rig: joined(lambda setup, held: change(rig, setup, held[1]).bind(lambda state: held[0].write(rig, state)), LightRig.setup.read(call.identity, rig), states(call.identity, rig)))
        .map(lambda _: Done())
    )


def referenced_image(recipe: Callable[[RigState], ReferenceImage], holder: bpy.types.Object, setup: RigSetup, state: RigState, identity: Identity) -> Outcome[RigState]:
    """Renders the recipe into the rig's owned scene-linear reference image, removing unused reference images, returning the state holding the recipe."""
    chosen_recipe = recipe(state)
    config = PyOpenColorIO.GetCurrentConfig()
    return (
        Generated(
            ownership=LightRig.reference,
            content=content_hash(RigState, chosen_recipe, config.getCacheID().encode(), arrays=(numpy.asarray(setup.size, dtype=numpy.int64),)),
            name=f"{holder.name} Reference",
            plane=lambda: chosen_recipe.plane(setup.size).map(Some),
            tag=Tag(space=Some(PyOpenColorIO.ROLE_SCENE_LINEAR), view_as_render=Some(True)),
        )
        .made(identity, of=Some(holder))
        .bind(lambda image: written(setup, ("reference",), image.to_optional()))
        .bind(lambda _: LightRig.reference.removed(identity))
        .map(lambda _: msgspec.structs.replace(state, recipe=chosen_recipe))
    )


# --- [PLACEMENT]


def rigged(target: bpy.types.Object, existing: Option[bpy.types.Object], context: bpy.types.Context, identity: Identity) -> Outcome[tuple[bpy.types.Object, ...]]:
    """Places rig about target, rolling back created data and world swap on fault.

    Args:
        target: Target object.
        existing: Rig empty to place again from stored setup, `Nothing` to build one from target setup.
        context: Context supplying scene, view layer, and window manager for view axes.
        identity: Identity binding attachment and marking owned data.

    Returns:
        Lights in placement order, or `absent`, setup read, bounds or orientation, reference, placement, and write faults.
    """

    def placing(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, config: PyOpenColorIO.Config, rollback: ExitStack) -> Outcome[tuple[bpy.types.Object, ...]]:
        members = (target, *descendants(target, layer))

        def measured(setup: RigSetup, state: RigState, /) -> Outcome[tuple[Matrix, float, PlacedRig]]:
            def prepared(frame: tuple[Matrix, float], measurement: Option[LightingReading], /) -> Outcome[tuple[Matrix, float, PlacedRig]]:
                pose, radius = frame
                return (
                    state.rig
                    .placements(config, radius, measurement)
                    .bind(lambda placed: placed.to_result_with(lambda: Fault.of(Reason.ABSENT, setup, member="reference")))
                    .map(lambda placed: (pose, radius, placed))
                )

            return joined(prepared, rig_frame(scene, layer, context, target, members, setup), lighting(setup.reference, config))

        def lights(rig: bpy.types.Object, home: bpy.types.Collection, placed: PlacedRig, *, alone: bool) -> Outcome[tuple[bpy.types.Object, ...]]:
            aim = Snapshot.of(bpy.types.TrackToConstraint, {("target",): IdName.of(rig), ("track_axis",): "TRACK_NEGATIVE_Z", ("up_axis",): "UP_Y"})
            count = len(placed.lights)
            stale = tuple(block for block, mark in LightRig.lights.held(identity) if mark.of == Some(rig) and mark.slot.filter(lambda slot: slot < count).is_none())

            def spawned_light(slot: int, placement: PlacedLight, power: float) -> Outcome[bpy.types.Object]:
                kind, values = emitted(placement, power)
                light_label = f"{target.name} {label(placement.light.role.name.lower())}"

                def configured(item: bpy.types.Object, light_data: bpy.types.Light) -> Outcome[bpy.types.Object]:
                    state = ObjectState(
                        parent=Some(Handle.of(rig)),
                        values=Some(Snapshot.of(bpy.types.Object, {("lightgroup",): light_group(item.name)})),
                        placement=Some(Matrix.Translation(placement.location)),
                        constraints=Some({"Aim": StackEntry(kind="TRACK_TO", values=Some(aim))}),
                    )
                    return (
                        LIGHT_TYPE
                        .write(light_data, kind)
                        .bind(lambda _: state.apply(item))
                        .bind(lambda _: assigned(light_data.type_recast(), values))
                        .bind(lambda _: ies_reconciled(light_data, placement.light.ies_profile, identity))
                        .map(lambda _: item)
                    )

                return owned_object(
                    (LightRig.lights, LightRig.data), light_label, partial(bpy.data.lights.new, light_label, kind), home, identity, of=Some(rig), slot=Some(slot), scope=Some(rollback)
                ).bind(lambda pair: configured(*pair))

            def joined_to(lit_items: tuple[bpy.types.Object, ...]) -> Outcome[tuple[bpy.types.Object, ...]]:
                def write_links(item: bpy.types.Object, /) -> Outcome[object]:
                    return linked(item, RECEIVERS, members, LINK_STATE.prop.default, target, context, identity) if alone else RECEIVERS.write(item.light_linking, None)

                return accumulated(map(write_links, lit_items)).map(lambda _: lit_items)

            def backed() -> Outcome[None]:
                return placed.background.map(
                    lambda background: swapped(
                        LightRig.world,
                        {("lighting", "source"): BackdropSource.COLOR.name, ("lighting", "color"): background.color, ("lighting", "strength"): background.strength},
                        scene,
                        identity,
                        Some(rollback),
                    ).map(lambda _: None)
                ).default_with(lambda: reverted(LightRig.world, scene, identity).map(lambda _: None))

            return (
                accumulated(placement.power for placement in placed.lights)
                .bind(lambda powers: paired(accumulated(spawned_light(slot, placement, power) for slot, (placement, power) in enumerate(zip(placed.lights, powers))), backed()))
                .bind(lambda pair: joined_to(pair[0]))
                .bind(lambda lit_items: released(stale).bind(lambda _: LightRig.data.removed(identity)).map(lambda _: lit_items))
            )

        def built(attached: Attached[RigSetup], store: Stored[RigState], state: RigState, placement: tuple[Matrix, float, PlacedRig]) -> Outcome[tuple[bpy.types.Object, ...]]:
            setup = attached.struct(source)
            matrix, radius, placed = placement
            display = Snapshot.of(bpy.types.Object, {("empty_display_type",): "SPHERE", ("empty_display_size",): radius})
            follow = Snapshot.of(bpy.types.ChildOfConstraint, {("target",): IdName.of(target)})

            def copied(rig: bpy.types.Object) -> Outcome[bpy.types.Object]:
                return Snapshot.capture(setup).bind(lambda held: held.apply(attached.struct(rig)).outcome).bind(lambda _: store.write(rig, state)).map(lambda _: rig)

            def empty(home: bpy.types.Collection) -> Outcome[bpy.types.Object]:
                return existing.map(Ok).default_with(
                    lambda: spawned(f"{target.name} Rig", None, home).bind(lambda rig: LightRig.empty.owned(identity, rig, of=Some(target), filled=copied, scope=Some(rollback)))
                )

            return LightRig.collection.made(identity, lambda: created(Some(scene.collection), f"{target.name} Rig"), of=Some(target), scope=Some(rollback)).bind(
                lambda home: empty(home).bind(
                    lambda rig: (
                        ObjectState(values=Some(display), placement=Some(matrix), constraints=Some({"Follow": StackEntry(kind="CHILD_OF", values=Some(follow))}))
                        .apply(rig)
                        .bind(lambda _: called(bpy.ops.constraint.childof_set_inverse, {"constraint": "Follow", "owner": "OBJECT"}, override=Some(context.temp_override(object=rig))))
                        .bind(lambda _: lights(rig, home, placed, alone=setup.linked))
                    )
                )
            )

        source = existing.default_value(target)
        return joined(lambda bound, held: measured(bound.struct(source), held[1]).bind(lambda planned: built(bound, *held, planned)), LightRig.setup.bound(identity), states(identity, source))

    with ExitStack() as rollback:
        return retained(
            joined(lambda scene, view_layer: placing(scene, view_layer, PyOpenColorIO.GetCurrentConfig(), rollback), rooted(bpy.types.Scene, context), rooted(bpy.types.ViewLayer, context)), rollback
        )


# --- [COMPOSITION] ----------------------------------------------------------------------


@Operator.of(Empty)
def rig_place(call: Call[Empty]) -> Outcome[Done]:
    """Places the rig about the active object, or about the target of the active rig empty."""
    return (
        rooted(bpy.types.ViewLayer, call.context)
        .bind(active_object)
        .bind(lambda item: served(call.identity, item))
        .bind(lambda target: rigged(target, LightRig.empty.found(call.identity, of=Some(target)), call.context, call.identity))
        .map(lambda lights: Done(notes=(("INFO", f"Placed {len(lights)} lights"),)))
    )


@Operator.of(RigPick, invoke=Some(Popup.search()), primary=Some("name"))
def rig_pick(call: Call[RigPick]) -> Outcome[Done]:
    """Sets the resolved rig's layout from the catalog."""
    return restated(call, lambda _rig, _setup, state: Ok(msgspec.structs.replace(state, rig=RIGS[call.properties.name])))


@Operator.of(Empty)
def rig_arrange(call: Call[Empty]) -> Outcome[Done]:
    """Converts the resolved rig's matched lights to the arranged lights its reference reading derives."""
    return restated(
        call,
        lambda rig, setup, state: (
            lighting(setup.reference, PyOpenColorIO.GetCurrentConfig())
            .bind(state.rig.arranged)
            .bind(lambda arranged: arranged.to_result_with(lambda: Fault.of(Reason.ABSENT, rig, member="reference")))
            .map(lambda arranged: msgspec.structs.replace(state, rig=msgspec.structs.replace(state.rig, layout=arranged)))
        ),
    )


@Operator.of(Empty)
def rig_remove(call: Call[Empty]) -> Outcome[Done]:
    """Removes the resolved rig's lights, empty, and collection."""
    return joined(
        lambda rig, scene: (
            reverted(LightRig.world, scene, call.identity)
            .bind(
                lambda _: released((
                    *LightRig.lights.serving(call.identity, rig),
                    rig,
                    *(held for target in Mark.read(call.identity, rig).bind(lambda mark: mark.of).to_list() for held in LightRig.collection.serving(call.identity, target)),
                ))
            )
            .bind(lambda count: accumulated((LightRig.data.removed(call.identity), LightRig.reference.removed(call.identity))).map(lambda counts: count + sum(counts)))
        ),
        rooted(bpy.types.ViewLayer, call.context)
        .bind(lambda layer: resolved(layer, call.identity))
        .filter_with(lambda rig: LightRig.empty.marked(call.identity, rig).is_some(), lambda rig: Fault.of(Reason.ABSENT, rig, member=LightRig.empty.key)),
        rooted(bpy.types.Scene, call.context),
    ).map(lambda count: Done(notes=(("INFO", f"Removed {count} rig data-blocks"),)))


@Operator.of(ReferencePick, invoke=Some(Popup.search()), primary=Some("name"))
def rig_reference_pick(call: Call[ReferencePick]) -> Outcome[Done]:
    """Renders a catalog reference as the matched rig image."""
    return restated(call, partial(referenced_image, lambda _: REFERENCES[call.properties.name][1], identity=call.identity))


@Operator.of(ReferenceDraw, invoke=Some(Popup.properties()))
def rig_reference_draw(call: Call[ReferenceDraw]) -> Outcome[Done]:
    """Draws a seeded reference as the matched rig image."""
    return restated(call, partial(referenced_image, lambda _: ReferenceImage.drawn(ReferenceDistribution[call.properties.distribution], call.properties.seed), identity=call.identity))


@Operator.of(GelPick, invoke=Some(Popup.search()), primary=Some("name"))
def rig_reference_gel(call: Call[GelPick]) -> Outcome[Done]:
    """Tints the reference with a catalog gel."""
    return restated(call, partial(referenced_image, lambda state: msgspec.structs.replace(state.recipe, tint=Gel[call.properties.name].value), identity=call.identity))


@Operator.of(Empty)
def rig_reference_apply(call: Call[Empty]) -> Outcome[Done]:
    """Renders the edited reference as the matched rig image."""
    return restated(call, partial(referenced_image, lambda state: state.recipe, identity=call.identity))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "GelPick",
    "LightRig",
    "ReferenceDraw",
    "ReferencePick",
    "RigPick",
    "rig_arrange",
    "rig_pick",
    "rig_place",
    "rig_reference_apply",
    "rig_reference_draw",
    "rig_reference_gel",
    "rig_reference_pick",
    "rig_remove",
]
