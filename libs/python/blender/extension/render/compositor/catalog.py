"""Scene compositor effect catalog: `Scene.compositor_effects` placement, rank and stage-border enforcement, moves, removal, holds, refresh, pointwise reads, entry commands, add menu, and refresh handlers."""

from collections.abc import Callable, Generator, Iterable, Iterator, Mapping, Sequence
from contextlib import contextmanager, ExitStack
from functools import cached_property, partial, reduce
from itertools import chain
from operator import or_
from types import MappingProxyType
from typing import Annotated, Final, final, TYPE_CHECKING

from bl_ui.properties_compositor import SCENE_MT_add_compositor_effect
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
from typing_extensions import TypeForm

from rasm.imaging.geometry.frames import Raster
from rasm.records.faults import accumulated, Fault, joined, Outcome, paired, Reason, typed
from rasm.records.trees import reached

from ...commands.invocations import Open
from ...commands.operators import Answer, Call, Done, Empty, Operator, Unchanged
from ...commands.placements import Placement, PopupKind, PopupTarget
from ...data.ids.ownership import Mark, Ownership, retained
from ...data.ids.references import Handle
from ...data.lifecycle.events import updated
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Declaration, DepsgraphHandler, Subscription, UnitHandler
from ...data.rna.descriptors import Descriptor, Value, written
from ...data.rna.enums import choices
from ...data.rna.paths import rna_definition, rooted
from ...data.rna.properties import Callbacks, rebound
from ...data.rna.snapshots import Snapshot
from ...errors import HostReason
from ...files.interchange import dropped_in, Interchange
from ...nodes.interface import item_key
from ...scene import cameras
from ...ui.elements.menus import Append, Menu, Submenus
from ...ui.layout.rows import Opens, OperatorButton
from ..outputs.framing import FrameSize
from ..outputs.results import RENDER_ORIGINS
from . import holds
from .effects import CompositorEffect, CompositorRecord, Entry, FromFile, Mix
from .entries import added_entry, EXECUTING, keeping_active, marked, Named, Pinned, relocated, StackEnd, Toward
from .inputs import captured, defaulted, entered, FRAMING, PreviewFrame, restored, valued
from .masks import BLEND, MODE, OPACITY
from .working_space import WORKING_SPACE

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [CONSTANTS] ------------------------------------------------------------------------

TREE_ICON: Final = Descriptor.of(bpy.types.SpaceNodeEditor, ("tree_type",), bpy.types.EnumProperty).prop.enum_items[rna_definition(bpy.types.CompositorNodeTree).identifier].icon

# --- [MODELS] ---------------------------------------------------------------------------


class Choice(bpy.types.PropertyGroup):
    """Offered effect a command adds, its items the offering rows."""

    kind: Annotated[str, bpy.props.EnumProperty(name="Effect", description="Offered effect", items=())]


class Shift(Named):
    """Named entry and requested move."""

    toward: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Toward",
            items=choices((
                *((move.name, move.name.title(), f"Move effect one place {move.name.lower()} the stack") for move in Toward),
                ("PROCESSING_ORDER", "Processing Order", "Move effect into processing order"),
            )),
            default="PROCESSING_ORDER",
        ),
    ]


class Owned(msgspec.Struct, frozen=True, kw_only=True):
    """Entry whose group holds the ownership mark of an offered effect."""

    entry: bpy.types.SceneCompositorEffect
    row: CompositorEffect


@final
class Phase(msgspec.Struct, frozen=True, kw_only=True):
    """Run of ranked effects in processing order under its key, each member one rank, the add menu filing them under the key's display name."""

    key: Key
    members: tuple[CompositorEffect | tuple[CompositorEffect, ...], ...]

    @property
    def ranked(self) -> tuple[tuple[CompositorEffect, ...], ...]:
        """Effects of each rank in order."""
        return tuple(member if isinstance(member, tuple) else (member,) for member in self.members)


class StageBorder(msgspec.Struct, frozen=True, kw_only=True):
    """Ordering invariant refusing drops or moves that place any trailing effect before any leading effect."""

    leading: frozenset[Key]
    trailing: frozenset[Key]
    description: str = ""

    def crosses(self, order: Sequence[Key]) -> bool:
        """Returns whether any trailing key precedes any leading key in `order`."""
        lead_max = max((index for index, key in enumerate(order) if key in self.leading), default=-1)
        trail_min = min((index for index, key in enumerate(order) if key in self.trailing), default=len(order))
        return trail_min < lead_max

    def check(self, order: Sequence[Key], subject: object) -> Outcome[None]:
        """Refuses `order` when a trailing effect crosses ahead of a leading effect."""
        return Error(Fault.of(Reason.OUTSIDE, subject, tuple(order), member=self.description or "stage border")) if self.crosses(order) else Ok(None)


# --- [SERVICES] -------------------------------------------------------------------------


class OfferedEffects(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Effects an extension offers in phases, their pinned groups, stage borders refusing cross-stage moves, commands editing entries, add menu, and refresh handlers."""

    # --- [STATE]

    phases: tuple[Phase, ...]
    pinned: tuple[Pinned, ...] = ()
    borders: tuple[StageBorder, ...] = ()

    # --- [OFFERED_ROWS]

    @cached_property
    def rows(self) -> tuple[CompositorEffect, ...]:
        """Offered effects in rank order."""
        return tuple(row for phase in self.phases for rank in phase.ranked for row in rank)

    @cached_property
    def keyed(self) -> Mapping[Key, CompositorEffect]:
        """Offered effects by each ownership key of their groups."""
        return MappingProxyType({owner.key: row for row in self.rows for owner in row.ownerships})

    @cached_property
    def ranks(self) -> Mapping[Key, tuple[int, Phase, bool]]:
        """Resolved global rank, phase, and exclusivity of each offered effect by record key."""
        slots = ((phase, slot, members) for phase in self.phases for slot, members in zip(phase.members, phase.ranked, strict=True))
        return MappingProxyType({row.kind: (index, phase, isinstance(slot, tuple)) for index, (phase, slot, members) in enumerate(slots) for row in members})

    def rank(self, row: CompositorEffect) -> int:
        """Position of the phase member holding the effect, across every phase."""
        return self.ranks[row.kind][0]

    def phase(self, row: CompositorEffect) -> Phase:
        """Phase holding the effect."""
        return self.ranks[row.kind][1]

    def rivals(self, row: CompositorEffect, other: CompositorEffect) -> bool:
        """Whether two effects share an exclusive rank, a stack holding one entry of either."""
        index, _, exclusive = self.ranks[row.kind]
        return exclusive and index == self.rank(other)

    @cached_property
    def form(self) -> TypeForm[CompositorRecord]:
        """Union of offered record types."""
        return reduce(or_, (row.record for row in self.rows))

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Frame size attachment camera frame derivation binds, and the cell of scenes under execution."""
        return (FrameSize.attachment, EXECUTING)

    def standalone(self, scene: bpy.types.Scene) -> Outcome[tuple[CompositorEffect, ...]]:
        """Effects whose scene-seeded records need neither render passes nor a chosen file."""
        return accumulated(row.seeded(scene).map(lambda record: (row, record.requested)) for row in self.rows if not isinstance(row.source, FromFile)).map(
            lambda found: tuple(row for row, request in found if request is None)
        )

    def offering(self, kind: Key | type[CompositorRecord]) -> Outcome[CompositorEffect]:
        """Finds the effect of a record key or exact record type."""
        key = kind if isinstance(kind, str) else item_key(kind)
        return option.of_optional(self.keyed.get(key)).to_result_with(partial(Fault.of, Reason.ABSENT, tuple(row.kind for row in self.rows), member=key))

    # --- [ENTRIES]

    def owned(self, identity: Identity, scene: bpy.types.Scene) -> tuple[Owned, ...]:
        """Returns entries offered effects own, with their effects, in stack order."""
        return tuple(Owned(entry=entry, row=self.keyed[mark.key]) for entry, mark in marked(identity, scene) if mark.key in self.keyed)

    def row(self, identity: Identity, entry: bpy.types.SceneCompositorEffect) -> Option[CompositorEffect]:
        """Returns the offered effect owning entry's group."""
        return option.of_optional(entry.node_group).bind(partial(Mark.read, identity)).bind(lambda mark: option.of_optional(self.keyed.get(mark.key)))

    def found(self, identity: Identity, scene: bpy.types.Scene, name: str) -> Outcome[Owned]:
        """Finds named owned entry, skipping user groups."""
        return (
            option
            .of_optional(scene.compositor_effects.get(name))
            .bind(lambda entry: self.row(identity, entry).map(lambda row: Owned(entry=entry, row=row)))
            .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=name))
        )

    def held(self, identity: Identity, scene: bpy.types.Scene) -> tuple[CompositorEffect, ...]:
        """Returns effects holding an entry in the scene, in declaration order."""
        kinds = frozenset(held.row.kind for held in self.owned(identity, scene))
        return tuple(row for row in self.rows if row.kind in kinds)

    def pointwise(self, identity: Identity, entry: bpy.types.SceneCompositorEffect) -> Outcome[tuple[CompositorEffect, Entry, Mapping[Key, Value]]]:
        """Reads an owned entry of a pointwise effect replacing its input or blending under no mask at the plain mode and full opacity."""

        def plain(row: CompositorEffect, record: Entry, values: Mapping[Key, Value]) -> Outcome[tuple[CompositorEffect, Entry, Mapping[Key, Value]]]:
            unmixed = row.mix is Mix.REPLACE or (not record.blend.masks and all(values.get(item_key(BLEND, socket.key)) == socket.default_value for socket in (MODE, OPACITY)))
            return paired(
                Ok(None) if row.pointwise else Error(Fault.of(Reason.OUTSIDE, entry.name, row.kind, member="pointwise effects")),
                Ok(None) if unmixed else Error(Fault.of(Reason.OUTSIDE, entry.name, record.blend, member=f"plain {BLEND}")),
            ).map(lambda _: (row, record, values))

        return (
            self
            .row(identity, entry)
            .to_result_with(partial(Fault.of, Reason.ABSENT, entry.name, member="offered effect"))
            .bind(lambda row: joined(lambda record, capture: plain(row, record, valued(capture)), row.read(identity, entry), captured(identity, entry)))
        )

    # --- [PLACEMENT]

    @cached_property
    def pinned_tail(self) -> frozenset[Key]:
        """Ownership keys reserved at the stack end."""
        return frozenset(row.ownership.key for row in self.pinned if row.edge is StackEnd.TAIL)

    def check_position(self, order: Sequence[bpy.types.SceneCompositorEffect], marks: Mapping[bpy.types.SceneCompositorEffect, Mark], at: int, row: CompositorEffect, subject: object) -> Outcome[None]:
        """Checks stage borders over the prospective insertion without editing the scene."""
        match self.borders:
            case ():
                return Ok(None)
            case borders:

                def kinds(entries: Sequence[bpy.types.SceneCompositorEffect]) -> Iterator[Key]:
                    return (effect.kind for entry in entries if entry in marks for effect in (self.keyed.get(marks[entry].key),) if effect is not None)

                proposed = (*kinds(order[:at]), row.kind, *kinds(order[at:]))
                return accumulated(border.check(proposed, subject) for border in borders).map(lambda _: None)

    def position(self, order: Sequence[bpy.types.SceneCompositorEffect], marks: Mapping[bpy.types.SceneCompositorEffect, Mark], row: CompositorEffect) -> int:
        """Index immediately before the first later rank or trailing pinned entry."""
        rank = self.rank(row)
        return next(
            (
                index
                for index, entry in enumerate(order)
                for mark in (marks.get(entry),)
                if mark is not None and (mark.key in self.pinned_tail or ((other := self.keyed.get(mark.key)) is not None and self.rank(other) > rank))
            ),
            len(order),
        )

    def placed(
        self,
        identity: Identity,
        scene: bpy.types.Scene,
        row: CompositorEffect,
        record: Entry,
        *,
        preview: Option[PreviewFrame] = NOTHING,
        rasters: Option[tuple[Raster, Raster]] = NOTHING,
        values: Mapping[Key, Value] = MappingProxyType({}),
    ) -> Outcome[bpy.types.SceneCompositorEffect]:
        """Places an entry with initial inputs at its rank, returning the occupant of an exclusive slot when held."""
        marks = dict(marked(identity, scene))
        existing = next((entry for entry, mark in marks.items() if (other := self.keyed.get(mark.key)) is not None and self.rivals(row, other)), None)
        match existing:
            case bpy.types.SceneCompositorEffect():
                return Ok(existing)
            case None:
                order = tuple(scene.compositor_effects)
                at = self.position(order, marks, row)
                with keeping_active(scene), ExitStack() as rollback:
                    return retained(
                        self
                        .check_position(order, marks, at, row, row.title)
                        .bind(lambda _: row.appended(identity, scene, record, preview=preview, rasters=rasters, at=Some(at), scope=Some(rollback)))
                        .bind(lambda entry: entered(identity, entry, values).map(lambda _: entry) if values else Ok(entry))
                        .bind(lambda entry: holds.hold(identity, scene, row.kind, row.holds, scope=Some(rollback)).map(lambda _: entry)),
                        rollback,
                    )

    def assigned(self, identity: Identity, scene: bpy.types.Scene, record: CompositorRecord) -> Outcome[bpy.types.SceneCompositorEffect]:
        """Writes the earliest entry of the record's type or places a new one."""

        def assigned_row(row: CompositorEffect) -> Outcome[bpy.types.SceneCompositorEffect]:
            return (
                option
                .of_optional(next(row.entries(identity, scene), None))
                .map(lambda entry: row.revised(identity, scene, entry, lambda _: Ok(record)).map(lambda _: entry))
                .default_with(lambda: self.placed(identity, scene, row, Entry(record)))
            )

        return self.offering(type(record)).bind(assigned_row)

    def moved(self, identity: Identity, scene: bpy.types.Scene, name: str, toward: Option[Toward]) -> Outcome[bool]:
        """Moves named owned entry one step or into its rank, refusing moves that cross any declared `StageBorder`."""

        def moved_entry(held: Owned) -> Outcome[bool]:
            order = tuple(scene.compositor_effects)
            marks = dict(marked(identity, scene))
            others = tuple(entry for entry in order if entry != held.entry)
            at = toward.map(lambda step: step.stepped(order.index(held.entry), len(order))).default_with(lambda: self.position(others, marks, held.row))
            return self.check_position(others, marks, at, held.row, held.entry.name).bind(lambda _: relocated(scene, held.entry, at))

        return self.found(identity, scene, name).bind(moved_entry)

    def removed(self, identity: Identity, scene: bpy.types.Scene, name: str) -> Outcome[None]:
        """Removes owned entry, unused groups, and last-entry holds."""

        def removed_entry(held: Owned) -> Outcome[None]:
            row = held.row
            with keeping_active(scene), ExitStack() as rollback:
                released = Ok(None) if any(entry != held.entry for entry in row.entries(identity, scene)) else self.release(identity, scene, row, scope=Some(rollback))
                removed = retained(
                    released.bind(lambda _: catch(scene.compositor_effects.remove, exception=RuntimeError)(held.entry).map_error(partial(Fault.of, HostReason.REFUSED, scene))), rollback
                )
                return removed.bind(lambda _: accumulated(owner.removed(identity) for owner in row.ownerships)).map(lambda _: None)

        return self.found(identity, scene, name).bind(removed_entry)

    # --- [SCENE_SETTINGS]

    def release(self, identity: Identity, scene: bpy.types.Scene, row: CompositorEffect, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
        """Restores held scene settings and prior camera values left unchanged, reapplying camera holds of remaining effects."""
        with ExitStack() as rollback:
            released = holds.release(identity, scene, row.kind, scope=Some(rollback))
            camera_values = (
                released.bind(lambda _: cameras.released(identity, scope=Some(rollback))).bind(
                    lambda _: accumulated(
                        cameras.required(offered.holds.cameras, target, identity, scope=Some(rollback))
                        for target in bpy.data.scenes
                        for offered in self.held(identity, target)
                        if (target, offered.kind) != (scene, row.kind)
                    ).map(lambda _: None)
                )
                if row.holds.cameras.tree.rows
                else released
            )
            return retained(camera_values, rollback, scope)

    # --- [REFRESHING]

    def refreshed(self, identity: Identity, scene: bpy.types.Scene) -> Outcome[bool]:
        """Separates per-entry groups, places missing pinned entries, and releases stale holds, answering whether an entry changed."""

        def separated(entry: bpy.types.SceneCompositorEffect, owner: Ownership[bpy.types.NodeTree], group: bpy.types.NodeTree) -> Outcome[bool]:
            with ExitStack() as rollback:

                def placed(copy: bpy.types.NodeTree, values: Snapshot) -> Outcome[bool]:
                    rollback.callback(lambda: identity.telemetry.faulted(written(entry, ("node_group",), group).bind(lambda _: restored(identity, entry, values))))
                    return written(entry, ("node_group",), copy).bind(lambda _: restored(identity, entry, values)).map(lambda _: True)

                return retained(
                    joined(placed, typed(bpy.types.NodeTree, group, group.copy()).bind(lambda copied: owner.owned(identity, copied, of=Some(scene), scope=Some(rollback))), captured(identity, entry)),
                    rollback,
                )

        def placed_pinned(pinned: Pinned, group: bpy.types.CompositorNodeTree) -> Outcome[bool]:
            with keeping_active(scene), ExitStack() as rollback:
                at = Some(0) if pinned.edge is StackEnd.HEAD else NOTHING
                return retained(added_entry(rollback, scene, group, name=Some(pinned.named), at=at, enables=pinned.enables).map(lambda _: True), rollback)

        held = tuple((entry, mark, row) for entry, mark in marked(identity, scene) for row in option.of_optional(self.keyed.get(mark.key)).to_list())
        personal = tuple((entry, owner, group) for entry, mark, row in held for owner in (row.ownerships[1],) if mark.key == owner.key for group in option.of_optional(entry.node_group).to_list())
        keeper = {group.session_uid: entry for entry, _, group in reversed(personal)}
        absent = (
            (pinned, groups[0])
            for pinned in self.pinned
            for groups in (tuple(group for group, mark in pinned.ownership.held(identity) if mark.of == Some(scene)),)
            if groups and not any(entry.node_group in groups for entry in scene.compositor_effects)
        )
        steps = chain((partial(separated, entry, owner, group) for entry, owner, group in personal if keeper[group.session_uid] != entry), (partial(placed_pinned, *row) for row in absent))
        return reduce(lambda state, step: state.bind(lambda changed: step().map(lambda wrote: changed | wrote)), steps, Ok(False)).bind(
            lambda changed: (
                holds
                .holding(identity, scene)
                .bind(lambda pair: accumulated(self.release(identity, scene, row) for row in self.rows if row.kind in pair[1].default_value({}) if next(row.entries(identity, scene), None) is None))
                .map(lambda _: changed)
            )
        )

    # --- [COMMANDS]

    @cached_property
    def choice(self) -> type[Choice]:
        """Form choosing one offered effect, an item per row under its key, title, and record documentation."""
        return rebound(Choice, kind=Callbacks(items=choices((row.kind, row.title, row.description) for row in self.rows)))

    @cached_property
    def adding(self) -> Operator[Choice]:
        """Command adding the chosen effect at its rank."""
        return Operator.of(self.choice)(self.add_effect)

    @cached_property
    def opening(self) -> tuple[tuple[CompositorEffect, FromFile, Operator[Empty]], ...]:
        """Effects opened from files with their sources and per-row commands, the drop handler's operators."""

        def command(row: CompositorEffect, opened: FromFile) -> Operator[Empty]:
            return Operator(form=Empty, named=Some(f"add_{row.kind}"), invoke=Some(Open[Empty](extensions=lambda _: opened.extensions())), run=partial(self.open_effect, row, opened.of))

        return tuple((row, opened, command(row, opened)) for row in self.rows for opened in (row.source,) if isinstance(opened, FromFile))

    @cached_property
    def moving(self) -> Operator[Shift]:
        """Command moving an entry one step or into its rank."""
        return Operator.of(Shift)(self.move_effect)

    @cached_property
    def removing(self) -> Operator[Named]:
        """Command removing an owned entry."""
        return Operator.of(Named)(self.remove_effect)

    @cached_property
    def resetting(self) -> Operator[Named]:
        """Command resetting an entry to its source record and interface defaults."""
        return Operator.of(Named, icon=Some("LOOP_BACK"))(self.reset_effect)

    @cached_property
    def menu(self) -> Menu:
        """Add menu of every effect in rank order, one submenu per phase, one flat list for a single phase."""
        openers = {row.kind: operator for row, _, operator in self.opening}
        buttons = tuple((self.phase(row).key, OperatorButton(target=openers.get(row.kind, Placement(self.adding, {"kind": row.kind})), keywords={"text": row.title})) for row in self.rows)
        return Menu(key=self.adding.key, description=self.adding.description, body=Submenus(entries=buttons, search=True))

    def add_effect(self, call: Call[Choice]) -> Outcome[Answer]:
        """Add the chosen effect at its rank."""
        return (
            rooted(bpy.types.Scene, call.context)
            .map(lambda scene: (scene, len(scene.compositor_effects)))
            .bind(
                lambda held: self.offering(call.properties.kind).bind(
                    lambda row: (
                        row
                        .seeded(held[0])
                        .bind(lambda record: self.placed(call.identity, held[0], row, Entry(record)))
                        .map(lambda entry: Done() if len(held[0].compositor_effects) > held[1] else Unchanged(reason=f"{entry.name} holds the rank of {row.title}"))
                    )
                )
            )
        )

    def open_effect(self, row: CompositorEffect, of: Callable[[str], CompositorRecord], call: Call[Empty]) -> Outcome[Answer]:
        """Add the effect at its rank, one entry per chosen file."""
        records = tuple(of(str(path)) for path in call.paths)
        return rooted(bpy.types.Scene, call.context).bind(lambda scene: accumulated(self.placed(call.identity, scene, row, Entry(record)) for record in records)).map(lambda _: Done())

    def reset_effect(self, call: Call[Named]) -> Outcome[Answer]:
        """Reset effect to defaults."""
        return (
            rooted(bpy.types.Scene, call.context)
            .bind(
                lambda scene: self.found(call.identity, scene, call.properties.name).bind(
                    lambda held: defaulted(call.identity, held.entry).bind(
                        lambda reset: held.row.seeded(scene).bind(lambda effect: held.row.write(call.identity, scene, held.entry, Entry(effect))).map(lambda changed: changed | reset)
                    )
                )
            )
            .map(lambda changed: Done() if changed else Unchanged(reason=f"{call.properties.name} holds defaults"))
        )

    def move_effect(self, call: Call[Shift]) -> Outcome[Answer]:
        """Move effect up, down, or to processing order."""
        return (
            rooted(bpy.types.Scene, call.context)
            .bind(lambda scene: self.moved(call.identity, scene, call.properties.name, option.of_optional(Toward.__members__.get(call.properties.toward))))
            .map(lambda changed: Done() if changed else Unchanged(reason=f"{call.properties.name} holds requested position"))
        )

    def remove_effect(self, call: Call[Named]) -> Outcome[Answer]:
        """Remove compositor effect."""
        return rooted(bpy.types.Scene, call.context).bind(lambda scene: self.removed(call.identity, scene, call.properties.name)).map(lambda _: Done())

    # --- [REGISTRATION]

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Outcome[Acquisitions]]:
        """Yields effects, commands, menus, handlers, and subscriptions."""

        def kept(scene: bpy.types.Scene, source: Option[bpy.types.Scene] = NOTHING, groups: frozenset[int] = frozenset()) -> Outcome[bool]:
            def rewritten(held: Owned) -> Outcome[bool]:
                reading = source.map(lambda evaluated: held.row.named(identity, evaluated, held.entry.name)).default_value(Ok(held.entry))
                return reading.bind(lambda entry: held.row.read(identity, entry)).bind(
                    lambda record: (
                        held.row.write(identity, scene, held.entry, record, source=source)
                        if source.is_some() or record.record.requested is not None or any(group.session_uid in groups for group in option.of_optional(held.entry.node_group).to_list())
                        else held.row.refreshed(identity, scene, held.entry)
                    )
                )

            return Ok(False) if scene.session_uid in EXECUTING[identity] else accumulated(rewritten(held) for held in self.owned(identity, scene)).map(any)

        def refreshed_scene(handle: Handle[bpy.types.Scene], groups: tuple[int, ...]) -> Outcome[Option[str]]:
            def update(scene: bpy.types.Scene) -> Outcome[Option[str]]:
                return (
                    Ok(NOTHING)
                    if scene.session_uid in EXECUTING[identity]
                    else self.refreshed(identity, scene).bind(lambda changed: kept(scene, groups=frozenset(groups)).map(lambda wrote: Some("Refresh Effects") if changed | wrote else NOTHING))
                )

            return handle.resolve().bind(update)

        with identity.scheduler.deferred(refreshed_scene) as defer:

            def loaded() -> Outcome[None]:
                return accumulated(
                    self.refreshed(identity, scene).bind(lambda _: kept(scene)).bind(lambda _: accumulated(holds.hold(identity, scene, row.kind, row.holds) for row in self.held(identity, scene)))
                    for scene in bpy.data.scenes
                ).map(lambda _: None)

            def affected(seeds: Iterable[bpy.types.ID]) -> tuple[int, ...]:
                changed = tuple(dict.fromkeys(seeds))
                users = bpy.data.user_map(key_types={"IMAGE", "NODETREE"}, value_types={"NODETREE"}) if changed else {}
                return tuple(block.session_uid for block in reached(changed, lambda block: users.get(block, ())) if isinstance(block, bpy.types.CompositorNodeTree))

            def edited(scene: bpy.types.Scene, updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
                groups = affected(original for update in updates if (source := update.id) is not None and isinstance(original := source.original, bpy.types.Image | bpy.types.CompositorNodeTree))
                seq.iter(lambda target: defer(Handle.of(target), groups))(
                    chain(
                        (scene,), (target for target in bpy.data.scenes if target != scene and any(entry.node_group and entry.node_group.session_uid in groups for entry in target.compositor_effects))
                    )
                )
                return Ok(None)

            def retagged() -> Outcome[None]:
                groups = affected(bpy.data.images)
                seq.iter(lambda scene: defer(Handle.of(scene), groups))(bpy.data.scenes)
                return Ok(None)

            def deferred_refresh() -> Outcome[None]:
                seq.iter(lambda scene: defer(Handle.of(scene), ()))(bpy.data.scenes)
                return Ok(None)

            spaces: frozenset[rna_enums.SpaceTypeItems] = frozenset({"NODE_EDITOR", "IMAGE_EDITOR"})
            yield Ok((
                RENDER_ORIGINS,
                WORKING_SPACE,
                *self.rows,
                self.moving,
                self.removing,
                self.resetting,
                self.adding,
                self.menu,
                Append(target=SCENE_MT_add_compositor_effect, rows=(Opens(target=PopupTarget(self.menu.key, PopupKind.MENU), keywords={"icon": TREE_ICON}),)),
                *(operator for _, _, operator in self.opening),
                *(
                    Interchange(key=row.kind, title=Some(row.title), extensions=opened.extensions(), importing=Some(operator), drop=partial(dropped_in, spaces))
                    for row, opened, operator in self.opening
                ),
                UnitHandler(handlers=bpy.app.handlers.load_post, body=loaded),
                DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=partial(updated, (bpy.types.Scene, bpy.types.Action, bpy.types.CompositorNodeTree, bpy.types.Image), edited)),
                DepsgraphHandler(handlers=bpy.app.handlers.frame_change_post, body=lambda scene, graph: kept(scene, option.of_optional(graph.scene_eval)).map(lambda _: None)),
                *(Subscription(owner=owner, setting=setting, body=deferred_refresh) for owner, setting in dict.fromkeys((*FRAMING.reads, *(read for row in self.rows for read in row.reads)))),
                *(Subscription(owner=bpy.types.Image, setting=bpy.types.Image.bl_rna.properties[name], body=retagged) for name in ("alpha_mode", "use_half_precision")),
            ))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Choice", "OfferedEffects", "Owned", "Phase", "StageBorder"]
