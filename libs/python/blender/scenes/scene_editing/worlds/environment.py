"""Own, reconcile, and restore scene worlds from environment settings."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import cached_property, partial
from typing import ClassVar

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, Done, Unchanged
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.addons.registration.forms import reconciling
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned, written
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.controls import Property
from rasm.editors.layout.members import Member
from rasm.editors.layout.sections import Section
from rasm.editors.layout.stores import Store
from rasm.nodes.trees.editing import emptied, tree_of
from rasm.nodes.trees.ownership import owned
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import accumulated, Fault, Outcome
from rasm.records.history import Retention
from rasm.records.names import label
from rasm.records.transactions import commit
from rasm.scene_editing.worlds.atmosphere import angular_sky, Sky, SKY_DEFAULT
from rasm.scene_editing.worlds.backdrops import active_slots, Backdrop, BackdropSource, Environment, RaySlot
from rasm.scene_editing.worlds.clouds import cloud_density, CLOUD_MATERIAL, CLOUD_MESH, CLOUD_OBJECT, cloud_place
from rasm.scene_editing.worlds.controls import backdrop_section
from rasm.scene_editing.worlds.shaders import world_graph

# --- [TYPES] ----------------------------------------------------------------------------

type WorldUpdate = Callable[[bpy.types.Scene, Identity], Outcome[None]]


class WorldEnvironment(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Environment attachment, owned worlds, operators, and section."""

    retention: Option[Callable[[Identity], Outcome[Retention]]] = NOTHING
    synchronize: Option[WorldUpdate] = NOTHING

    @staticmethod
    def refreshed(world: IdReference[bpy.types.World], identity: Identity, *, synchronize: Option[WorldUpdate] = NOTHING) -> Outcome[Option[str]]:
        """Reconciles world tree to its stored environment, naming no undo step."""

        def configured(held: bpy.types.World) -> Outcome[tuple[None, ...]]:
            return (
                tree_of(held)
                .bind(lambda tree: WorldEnvironment.attachment.read(identity, tree).bind(partial(_configured_world, held, tree, identity)))
                .bind(lambda _: accumulated(update(scene, identity) for update in synchronize.to_list() for scene in bpy.data.scenes if held in effective_worlds(scene)))
            )

        return world.resolve().bind(configured).map(lambda _: NOTHING)

    attachment: ClassVar[Attachment[Environment]] = Attachment(key="environment", form=Environment, owner=bpy.types.NodeTree, changed=Some(partial(reconciling, bpy.types.World, refreshed)))
    ownership: ClassVar[Ownership[bpy.types.World]] = Ownership(kind=bpy.types.World, key="environment", persistence=Persistence.USED)

    @cached_property
    def binding(self) -> Attachment[Environment]:
        """Environment attachment with its scene change callback."""
        return self.synchronize.map(
            lambda _: Attachment(
                key=self.attachment.key,
                form=self.attachment.form,
                owner=self.attachment.owner,
                changed=Some(partial(reconciling, bpy.types.World, partial(self.refreshed, synchronize=self.synchronize))),
            )
        ).default_value(self.attachment)

    @cached_property
    def commands(self) -> tuple[Operator[Empty], Operator[Empty]]:
        """World commands with the same scene change callback."""
        return _world_commands(self.synchronize)

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns attachment, ownership, and operators."""
        return self.binding, self.ownership, CLOUD_OBJECT, CLOUD_MESH, CLOUD_MATERIAL, *cloud_density.group.imported_ownership(), cloud_place, *self.commands

    def section(self) -> Section:
        """Returns environment, world settings, and place and restore buttons."""
        return Section(
            key="environment",
            rows=tuple(
                Property(target=Member(root=bpy.types.Context, path=("scene", "world", prop.identifier)))
                for prop in bpy.types.World.bl_rna.properties
                if prop.identifier.startswith(("sun_", "use_sun_")) or prop.identifier in {"lightgroup", "probe_resolution", "use_eevee_finite_volume"}
            ),
            header=(*(OperatorButton(target=target) for target in self.commands), OperatorButton(target=cloud_place, keywords={"text": "Add Cloud Layer"})),
            store=Some(
                Store(
                    attachment=self.binding,
                    host=Some(Member(root=bpy.types.Context, path=("scene", "world", "node_tree"))),
                    retention=self.retention,
                    fields={slot.name.lower(): backdrop_section for slot in RaySlot},
                )
            ),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def effective_worlds(owner: bpy.types.Scene | bpy.types.ViewLayer, /) -> tuple[bpy.types.World, ...]:
    """Returns distinct worlds used by the scene or view layer."""
    scene, layers = (owner, owner.view_layers) if isinstance(owner, bpy.types.Scene) else (owner.id_data, (owner,))
    return tuple(dict.fromkeys(world for layer in layers if (world := layer.world_override or scene.world) is not None)) if isinstance(scene, bpy.types.Scene) else ()


def following_atmosphere(world: bpy.types.World, identity: Identity, /) -> Outcome[Option[Sky]]:
    """Returns a World's atmospheric lighting settings when its primary source follows the Sun."""

    def follows(light: Backdrop) -> bool:
        return light.use_sun and angular_sky(light.source)

    return _authored_environment(world.node_tree, identity).map(lambda environment: environment.map(lambda held: held.lighting).filter(follows).map(lambda light: light.sky))


def _authored_environment(tree: bpy.types.NodeTree | None, identity: Identity, /) -> Outcome[Option[Environment]]:
    attachment = WorldEnvironment.attachment
    return (
        attachment.bound(identity).map(lambda attached: option.of_optional(tree).filter(attached.stored).map(attached.struct))
        if identity.identifier(attachment.key) in attachment.owner.bl_rna.properties
        else Ok(NOTHING)
    )


def _configured_world(world: bpy.types.World, tree: bpy.types.ShaderNodeTree, identity: Identity, environment: Environment, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bool]:
    primary = environment.lighting
    diameter = Some(primary.sky.sun_size).filter(lambda _: angular_sky(primary.source) and primary.sky.sun_disc)

    with ExitStack() as rollback:
        return commit(
            world_graph(environment)
            .bind(lambda graph: reconcile_tree(graph, tree, identity.manifest.id, scope=Some(rollback)))
            .bind(
                lambda changed: (
                    diameter
                    .map(lambda angle: written(world, ("sun_angle",), angle))
                    .default_value(Ok(NOTHING))
                    .map(lambda before: before.map(lambda value: rollback.callback(written, world, ("sun_angle",), value)).is_some() | changed)
                )
            ),
            rollback,
            scope,
        )


def swapped(row: Ownership[bpy.types.World], values: Mapping[RnaPath, Value], scene: bpy.types.Scene, identity: Identity, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.World]:
    """Apply the environment settings to the owned world and assign it to the scene."""
    predecessor = option.of_optional(scene.world)

    def built() -> Outcome[bpy.types.World]:
        name = f"{scene.name} {label(row.key)}"
        return build_id(catch(bpy.data.worlds.new, exception=RuntimeError)(name).map_error(partial(Fault.of, BlenderReason.REFUSED, name)), emptied)

    with ExitStack() as rollback:

        def displayed(attached: Attached[Environment], world: bpy.types.World) -> Outcome[bpy.types.World]:
            def configured(tree: bpy.types.ShaderNodeTree) -> Outcome[bool]:
                environment = attached.struct(tree)
                requested = Snapshot.of(Environment, values)
                return (
                    Snapshot
                    .capture(environment, Some(requested.selection(environment)), inactive=True)
                    .map(lambda before: rollback.callback(before.apply, environment))
                    .bind(lambda _: assigned(environment, values))
                    .bind(lambda _: _configured_world(world, tree, identity, environment, scope=Some(rollback)))
                )

            return (
                tree_of(world)
                .bind(configured)
                .bind(lambda _: written(scene, ("world",), world))
                .map(lambda _: rollback.callback(written, scene, ("world",), predecessor.to_optional()))
                .map(lambda _: world)
            )

        def acquired(attached: Attached[Environment]) -> Outcome[bpy.types.World]:
            return (
                predecessor
                .filter(lambda world: row.tag(identity.manifest.id, world).is_some())
                .map(Ok)
                .default_with(lambda: row.acquire(identity.manifest.id, built, source=predecessor, scope=Some(rollback)))
                .bind(partial(displayed, attached))
            )

        return commit(WorldEnvironment.attachment.bound(identity).bind(acquired), rollback, scope)


def reverted(row: Ownership[bpy.types.World], scene: bpy.types.Scene, identity: Identity) -> Outcome[Option[int]]:
    """Restores replaced world, returning count of removed unused owned worlds, `Nothing` without shown owned world."""
    return (
        option
        .of_optional(scene.world)
        .bind(lambda world: row.tag(identity.manifest.id, world))
        .map(lambda mark: written(scene, ("world",), mark.source.to_optional()).bind(lambda _: row.purge(identity.manifest.id)).map(Some))
        .default_value(Ok(NOTHING))
    )


def followers(tree: bpy.types.NodeTree, identity: Identity) -> Outcome[tuple[tuple[bpy.types.ShaderNodeTexSky | bpy.types.ShaderNodeTexEnvironment, float], ...]]:
    """Returns owned sun-following sky and environment nodes with the heading of the image sun, none without stored environment."""

    def followed(backdrop: Backdrop, source: bpy.types.Node) -> tuple[tuple[bpy.types.ShaderNodeTexSky | bpy.types.ShaderNodeTexEnvironment, float], ...]:
        match source:
            case bpy.types.ShaderNodeTexSky() as sky if (backdrop.source or SKY_DEFAULT) == sky.sky_type:
                return ((sky, 0.0),)
            case bpy.types.ShaderNodeTexEnvironment() as picture if backdrop.source == BackdropSource.HDRI.name:
                return ((picture, backdrop.heading),)
            case _:
                return ()

    def found(environment: Environment) -> tuple[tuple[bpy.types.ShaderNodeTexSky | bpy.types.ShaderNodeTexEnvironment, float], ...]:
        marked = owned(tree, identity.manifest.id)
        return tuple(
            follower for slot, backdrop in active_slots(environment) if backdrop.use_sun for source in option.of_optional(marked.get(slot.source)).to_list() for follower in followed(backdrop, source)
        )

    return _authored_environment(tree, identity).map(lambda environment: environment.map(found).default_value(()))


def _world_commands(synchronize: Option[WorldUpdate], /) -> tuple[Operator[Empty], Operator[Empty]]:
    def refreshed(scene: bpy.types.Scene, identity: Identity) -> Outcome[None]:
        return synchronize.map(lambda update: update(scene, identity)).default_value(Ok(None))

    @Operator.of(Empty)
    def environment_place(call: Call[Empty]) -> Outcome[Done]:
        """Shows the owned environment world on the scene."""

        def placed(scene: bpy.types.Scene) -> Outcome[Done]:
            with ExitStack() as rollback:
                return commit(swapped(WorldEnvironment.ownership, {}, scene, call.identity, Some(rollback)).bind(lambda _: refreshed(scene, call.identity)).map(lambda _: Done()), rollback)

        return context_member(call.context, bpy.types.Scene).bind(placed)

    @Operator.of(Empty)
    def environment_restore(call: Call[Empty]) -> Outcome[Answer]:
        """Shows the world the owned environment replaced."""
        return (
            context_member(call.context, bpy.types.Scene)
            .bind(
                lambda scene: reverted(WorldEnvironment.ownership, scene, call.identity).bind(
                    lambda changed: changed.map(lambda _: refreshed(scene, call.identity)).default_value(Ok(None)).map(lambda _: changed)
                )
            )
            .map(lambda change: change.map(lambda _: Done()).default_value(Unchanged(reason="Scene shows no owned environment")))
        )

    return environment_place, environment_restore


# --- [COMPOSITION] ----------------------------------------------------------------------

environment_place, environment_restore = _world_commands(NOTHING)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["WorldEnvironment", "WorldUpdate", "effective_worlds", "followers"]
