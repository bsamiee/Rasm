"""Worlds a scene owns, brought to its environment settings and back, and their controls."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import cached_property, partial
from typing import ClassVar

import bpy
from expression import NOTHING, Ok, Option, option
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.data_paths import DataPath
from rasm.addons.layout.forms import Form
from rasm.addons.layout.properties import Property
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declarations
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.addons.settings.definitions import reconciling
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.lights.emitters import effective_worlds
from rasm.lights.worlds.backdrops import active_slots, angular_sky, Backdrop, BackdropSource, Environment, RaySlot, SKY_DEFAULT, SKY_FIELDS, SOLAR_ANGLES
from rasm.lights.worlds.clouds import cloud_density, CLOUD_MATERIAL, CLOUD_MESH, CLOUD_OBJECT, cloud_place
from rasm.lights.worlds.shaders import world_graph
from rasm.lights.worlds.solar import SunFollower
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.trees.editing import emptied, tree_of
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import accumulated, combined, Fault, Outcome
from rasm.records.history import Retention
from rasm.records.names import label
from rasm.records.transactions import commit

# --- [TYPES] ----------------------------------------------------------------------------

type WorldUpdate = Callable[[bpy.types.Scene, Addon], Outcome[None]]


class WorldEnvironment(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Environment attachment, owned worlds, operators, and panel."""

    retention: Callable[[Addon], Outcome[Retention]] | None = None
    synchronize: Option[WorldUpdate] = NOTHING

    @staticmethod
    def refreshed(world: IdReference[bpy.types.World], addon: Addon, *, synchronize: Option[WorldUpdate] = NOTHING) -> Outcome[Option[str]]:
        """Reconciles world tree to its stored environment, naming no undo step."""

        def configured(held: bpy.types.World) -> Outcome[tuple[None, ...]]:
            return (
                tree_of(held)
                .bind(lambda tree: WorldEnvironment.attachment.read(addon, tree).bind(partial(_configured_world, held, tree, addon)))
                .bind(lambda _: accumulated(update(scene, addon) for update in synchronize.to_list() for scene in bpy.data.scenes if held in effective_worlds(scene)))
            )

        return world.resolve().bind(configured).map(lambda _: NOTHING)

    attachment: ClassVar[Attachment[Environment]] = Attachment(key="environment", form=Environment, owner=bpy.types.NodeTree, update=reconciling(bpy.types.World, refreshed))
    ownership: ClassVar[Ownership[bpy.types.World]] = Ownership(kind=bpy.types.World, key="environment", persistence=Persistence.USED)

    @cached_property
    def binding(self) -> Attachment[Environment]:
        """Environment attachment with its scene change callback."""
        return self.synchronize.map(
            lambda _: Attachment(
                key=self.attachment.key, form=self.attachment.form, owner=self.attachment.owner, update=reconciling(bpy.types.World, partial(self.refreshed, synchronize=self.synchronize))
            )
        ).default_value(self.attachment)

    @cached_property
    def commands(self) -> tuple[Operator, Operator]:
        """World commands with the same scene change callback."""
        return _world_commands(self.synchronize)

    def declarations(self, _addon: Addon) -> Declarations:
        """Returns attachment, ownership, and operators."""
        return self.binding, self.ownership, CLOUD_OBJECT, CLOUD_MESH, CLOUD_MATERIAL, *cloud_density.group.imported_ownership(), cloud_place, *self.commands

    @property
    def panel(self) -> Panel:
        """Environment and world settings with buttons that place and restore the environment."""
        return Panel(
            key="environment",
            items=(
                *tuple(
                    Property(DataPath(bpy.types.Context, f"scene.world.{prop.identifier}"))
                    for prop in bpy.types.World.bl_rna.properties
                    if prop.identifier.startswith(("sun_", "use_sun_")) or prop.identifier in {"lightgroup", "probe_resolution", "use_eevee_finite_volume"}
                ),
                Form(self.binding, host=DataPath(bpy.types.Context, "scene.world.node_tree"), retention=self.retention, controls={slot.name.lower(): backdrop_panel for slot in RaySlot}),
            ),
            header=(*(Button(target) for target in self.commands), Button(cloud_place, text="Add Cloud Layer")),
            default_closed=True,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _authored_environment(tree: bpy.types.NodeTree | None, addon: Addon, /) -> Outcome[Option[Environment]]:
    attachment = WorldEnvironment.attachment
    return (
        attachment.bound(addon).map(lambda attached: option.of_optional(tree).filter(attached.stored).map(attached.struct))
        if addon.identifier(attachment.key) in attachment.owner.bl_rna.properties
        else Ok(NOTHING)
    )


def _configured_world(world: bpy.types.World, tree: bpy.types.ShaderNodeTree, addon: Addon, environment: Environment, *, scope: ExitStack | None = None) -> Outcome[bool]:
    primary = environment.lighting
    angle: dict[str, Value] = {"sun_angle": primary.sky.sun_size} if angular_sky(primary.source) and primary.sky.sun_disc else {}

    with ExitStack() as rollback:
        return commit(
            world_graph(environment)
            .bind(lambda graph: reconcile_tree(graph, tree, addon.manifest.id, scope=rollback))
            .bind(lambda changed: write(world, angle, scope=rollback).map(lambda moved: bool(moved) or changed)),
            rollback,
            scope,
        )


def show_environment(scene: bpy.types.Scene, addon: Addon, scope: ExitStack | None = None) -> Outcome[bpy.types.World]:
    """Shows the environment world on a scene, built from its stored settings, in place of the world the scene has."""
    ownership, namespace = WorldEnvironment.ownership, addon.manifest.id
    shown, name = scene.world, f"{scene.name} {label(ownership.key)}"

    def new_world() -> Outcome[bpy.types.World]:
        return build_id(catch(bpy.data.worlds.new, exception=RuntimeError)(name).map_error(partial(Fault.of, BlenderReason.REFUSED, name)), emptied)

    def show(attached: Attached[Environment], world: bpy.types.World) -> Outcome[bpy.types.World]:
        return (
            tree_of(world)
            .bind(lambda tree: _configured_world(world, tree, addon, attached.struct(tree), scope=rollback))
            .bind(lambda _: write(scene, {"world": world}, scope=rollback))
            .map(lambda _: world)
        )

    with ExitStack() as rollback:
        held: Outcome[bpy.types.World] = Ok(shown) if shown is not None and ownership.tag(namespace, shown).is_some() else ownership.acquire(namespace, new_world, source=shown, scope=rollback)
        return commit(combined(WorldEnvironment.attachment.bound(addon), held).bind(show), rollback, scope)


def restore_world(scene: bpy.types.Scene, addon: Addon) -> Outcome[bool]:
    """Shows the world the environment replaced again, and returns whether the scene showed the environment."""
    ownership, namespace = WorldEnvironment.ownership, addon.manifest.id
    return (
        option
        .of_optional(scene.world)
        .bind(lambda world: ownership.tag(namespace, world))
        .map(lambda tag: write(scene, {"world": tag.source}).bind(lambda _: ownership.remove(namespace, unused=True)).map(lambda _: True))
        .default_value(Ok(False))
    )


def followers(tree: bpy.types.NodeTree, addon: Addon) -> Outcome[tuple[SunFollower, ...]]:
    """Returns the skies and images of a world that follow the sun, none without stored environment."""

    def follower(slot: RaySlot, backdrop: Backdrop, source: bpy.types.Node) -> tuple[SunFollower, ...]:
        match source:
            case bpy.types.ShaderNodeTexSky() as sky if (backdrop.source or SKY_DEFAULT) == sky.sky_type:
                return (SunFollower(node=sky, lights=slot is RaySlot.LIGHTING),)
            case bpy.types.ShaderNodeTexEnvironment() as picture if backdrop.source == BackdropSource.HDRI.name:
                return (SunFollower(node=picture, heading=backdrop.heading, lights=slot is RaySlot.LIGHTING),)
            case _:
                return ()

    def found(environment: Environment) -> tuple[SunFollower, ...]:
        marked = KeyedTree.of(tree, addon.manifest.id).nodes
        return tuple(
            held for slot, backdrop in active_slots(environment) if backdrop.use_sun for source in option.of_optional(marked.get(slot.source)).to_list() for held in follower(slot, backdrop, source)
        )

    return _authored_environment(tree, addon).map(lambda environment: environment.map(found).default_value(()))


def _world_commands(synchronize: Option[WorldUpdate], /) -> tuple[Operator, Operator]:
    def refreshed(scene: bpy.types.Scene, addon: Addon) -> Outcome[None]:
        return synchronize.map(lambda update: update(scene, addon)).default_value(Ok(None))

    @Operator.of()
    def environment_place(call: Call) -> Outcome[Finished]:
        """Shows the owned environment world on the scene."""

        def placed(scene: bpy.types.Scene) -> Outcome[Finished]:
            with ExitStack() as rollback:
                return commit(show_environment(scene, call.addon, rollback).bind(lambda _: refreshed(scene, call.addon)).map(lambda _: Finished()), rollback)

        return context_member(call.context, bpy.types.Scene).bind(placed)

    @Operator.of()
    def environment_restore(call: Call) -> Outcome[OperatorResult]:
        """Shows the world the owned environment replaced."""
        return (
            context_member(call.context, bpy.types.Scene)
            .bind(lambda scene: restore_world(scene, call.addon).bind(lambda shown: (refreshed(scene, call.addon) if shown else Ok(None)).map(lambda _: shown)))
            .map(lambda shown: Finished() if shown else Cancelled(reason="Scene shows no owned environment"))
        )

    return environment_place, environment_restore


def backdrop_panel(member: DataPath, /) -> Panel:
    """Draws controls for the ray slot named by the backdrop member."""
    field = member.path
    return Panel(key=item_key("environment", field), title="Reflection" if field == RaySlot.GLOSSY.name.lower() else label(field), items=(_draw_backdrop,), data=member, default_closed=True)


def _draw_backdrop(layout: bpy.types.UILayout, _context: bpy.types.Context, holder: BpyStruct, _addon: Addon, /) -> None:
    if not isinstance(holder, Backdrop):
        return
    seq.iter(lambda member: layout.prop(holder, member))(("source", "strength", "tint", "use_temperature", *(("temperature",) if holder.use_temperature else ())))
    match BackdropSource.__members__.get(holder.source):
        case BackdropSource.COLOR:
            layout.prop(holder, "color")
        case BackdropSource.GRADIENT:
            seq.iter(lambda member: layout.prop(holder, member))(("bottom", "top"))
        case BackdropSource.HDRI | BackdropSource.IMAGE as source:
            layout.template_ID(holder, "image", open="image.open")
            if holder.image is None:
                layout.template_filepath(holder, "path")
            fields = ("projection", "use_sun", "heading" if holder.use_sun else "rotation") if source is BackdropSource.HDRI else ("use_alpha",)
            seq.iter(lambda member: layout.prop(holder, member))(fields)
        case None:
            layout.prop(holder, "use_sun")
            pose = frozenset((*SOLAR_ANGLES, "sun_direction"))
            disc = frozenset(name for name, reachable in (("sun_size", holder.use_sun), ("sun_intensity", False)) if not holder.sky.sun_disc and not reachable)
            hidden = disc | (pose if holder.use_sun else frozenset())
            fields = SKY_FIELDS[holder.sky_model.default_value(SKY_DEFAULT)]
            seq.iter(lambda member: layout.prop(holder.sky, member))(member for member in fields if member not in hidden)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["WorldEnvironment"]
