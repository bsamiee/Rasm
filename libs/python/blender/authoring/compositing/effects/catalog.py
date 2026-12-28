"""Available scene compositor effects and native occurrence order."""

from collections.abc import Iterator, Mapping, Sequence
from contextlib import ExitStack
from functools import cached_property, partial, reduce
from itertools import chain
from operator import or_
from types import MappingProxyType
from typing import final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
from typing_extensions import TypeForm

from rasm.addons.addon import Addon
from rasm.addons.registration.declarations import Declaration
from rasm.compositing.effects import scene_settings
from rasm.compositing.effects.entries import EXECUTING, marked, Pinned, StackEnd, Toward
from rasm.compositing.effects.graph_inputs import PreviewFrame
from rasm.compositing.effects.inputs import captured, entered, entry_input, restored, valued
from rasm.compositing.effects.installation import CompositorEffect, FromFile
from rasm.compositing.effects.records import CompositorRecord, Entry, Mix
from rasm.compositing.operations.blending import BLEND, MODE, OPACITY
from rasm.datablocks.animation.curves import copy_animation
from rasm.datablocks.ids.ownership import Ownership, OwnershipTag
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.interfaces.controls import item_key
from rasm.rasters.frames import Raster
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason, typed
from rasm.records.fields import Identifier
from rasm.records.transactions import commit
from rasm.render.cameras import views
from rasm.render.compositor_effects import add_effect, Enabled, keeping_active, move_effect, remove_effect

# --- [TYPES] ----------------------------------------------------------------------------


@final
class Phase(msgspec.Struct, frozen=True, kw_only=True):
    """Run of ranked effects in processing order under its key, each member one rank, the add menu filing them under the key's display name."""

    key: Identifier
    members: tuple[CompositorEffect | tuple[CompositorEffect, ...], ...]

    @property
    def ranked(self) -> tuple[tuple[CompositorEffect, ...], ...]:
        """Effects of each rank in order."""
        return tuple(member if isinstance(member, tuple) else (member,) for member in self.members)


class StageBorder(msgspec.Struct, frozen=True, kw_only=True):
    """Ordering invariant refusing drops or moves that place any trailing effect before any leading effect."""

    leading: frozenset[Identifier]
    trailing: frozenset[Identifier]
    description: str = ""

    def crosses(self, order: Sequence[Identifier]) -> bool:
        """Returns whether any trailing key precedes any leading key in `order`."""
        lead_max = max((index for index, key in enumerate(order) if key in self.leading), default=-1)
        trail_min = min((index for index, key in enumerate(order) if key in self.trailing), default=len(order))
        return trail_min < lead_max

    def check(self, order: Sequence[Identifier], subject: object) -> Outcome[None]:
        """Refuses `order` when a trailing effect crosses ahead of a leading effect."""
        return Error(Fault.of(Reason.OUTSIDE, subject, tuple(order), member=self.description or "stage border")) if self.crosses(order) else Ok(None)


class Owned(msgspec.Struct, frozen=True, kw_only=True):
    """Entry whose group holds the ownership mark of an offered effect."""

    entry: bpy.types.SceneCompositorEffect
    row: CompositorEffect


class EffectCatalog(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Scene effects in editing order, with exclusive ranks, pinned groups and stage boundaries."""

    phases: tuple[Phase, ...]
    pinned: tuple[Pinned, ...] = ()
    borders: tuple[StageBorder, ...] = ()

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Scenes under execution."""
        return (EXECUTING,)

    # --- [EFFECTS]

    @cached_property
    def rows(self) -> tuple[CompositorEffect, ...]:
        """Offered effects in rank order."""
        return tuple(row for phase in self.phases for rank in phase.ranked for row in rank)

    @cached_property
    def keyed(self) -> Mapping[Identifier, CompositorEffect]:
        """Offered effects by each ownership key of their groups."""
        return MappingProxyType({owner.key: row for row in self.rows for owner in row.ownerships})

    @cached_property
    def ranks(self) -> Mapping[Identifier, tuple[int, Phase, bool]]:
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

    def standalone(self, scene: bpy.types.Scene) -> Outcome[tuple[CompositorEffect, ...]]:
        """Effects whose scene-seeded records need neither render passes nor a chosen file."""
        return accumulated(row.seeded(scene).map(lambda record: (row, record.requested)) for row in self.rows if not isinstance(row.source, FromFile)).map(
            lambda found: tuple(row for row, request in found if request is None)
        )

    def offering(self, kind: Identifier | type[CompositorRecord]) -> Outcome[CompositorEffect]:
        """Finds the effect of a record key or exact record type."""
        key = kind if isinstance(kind, str) else item_key(kind)
        return option.of_optional(self.keyed.get(key)).to_result_with(partial(Fault.of, Reason.ABSENT, tuple(row.kind for row in self.rows), member=key))

    # --- [ENTRIES]

    def owned(self, addon: Addon, scene: bpy.types.Scene) -> tuple[Owned, ...]:
        """Returns entries offered effects own, with their effects, in stack order."""
        return tuple(Owned(entry=entry, row=self.keyed[mark.key]) for entry, mark in marked(addon, scene) if mark.key in self.keyed)

    def row(self, addon: Addon, entry: bpy.types.SceneCompositorEffect) -> Option[CompositorEffect]:
        """Returns the offered effect owning entry's group."""
        return option.of_optional(entry.node_group).bind(partial(OwnershipTag.read, addon.manifest.id)).bind(lambda mark: option.of_optional(self.keyed.get(mark.key)))

    def found(self, addon: Addon, scene: bpy.types.Scene, name: str) -> Outcome[Owned]:
        """Finds named owned entry, skipping user groups."""
        return (
            option
            .of_optional(scene.compositor_effects.get(name))
            .bind(lambda entry: self.row(addon, entry).map(lambda row: Owned(entry=entry, row=row)))
            .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=name))
        )

    def held(self, addon: Addon, scene: bpy.types.Scene) -> tuple[CompositorEffect, ...]:
        """Returns effects holding an entry in the scene, in declaration order."""
        kinds = frozenset(held.row.kind for held in self.owned(addon, scene))
        return tuple(row for row in self.rows if row.kind in kinds)

    def pointwise(self, addon: Addon, entry: bpy.types.SceneCompositorEffect) -> Outcome[tuple[CompositorEffect, Entry, Mapping[Identifier, Value]]]:
        """Reads an owned entry of a pointwise effect replacing its input or blending under no mask at the plain mode and full opacity."""

        def plain(row: CompositorEffect, record: Entry, values: Mapping[Identifier, Value]) -> Outcome[tuple[CompositorEffect, Entry, Mapping[Identifier, Value]]]:
            unmixed = row.mix is Mix.REPLACE or (not record.blend.masks and all(values.get(item_key(BLEND, socket.key)) == socket.default_value for socket in (MODE, OPACITY)))
            return combined(
                Ok(None) if row.pointwise else Error(Fault.of(Reason.OUTSIDE, entry.name, row.kind, member="pointwise effects")),
                Ok(None) if unmixed else Error(Fault.of(Reason.OUTSIDE, entry.name, record.blend, member=f"plain {BLEND}")),
            ).map(lambda *_: (row, record, values))

        return (
            self
            .row(addon, entry)
            .to_result_with(partial(Fault.of, Reason.ABSENT, entry.name, member="offered effect"))
            .bind(lambda row: combined(row.read(addon, entry), captured(addon, entry)).bind(lambda record, capture: plain(row, record, valued(capture))))
        )

    # --- [PLACEMENT]

    @cached_property
    def pinned_tail(self) -> frozenset[Identifier]:
        """Ownership keys reserved at the stack end."""
        return frozenset(row.ownership.key for row in self.pinned if row.edge is StackEnd.TAIL)

    def check_position(
        self, order: Sequence[bpy.types.SceneCompositorEffect], marks: Mapping[bpy.types.SceneCompositorEffect, OwnershipTag], at: int, row: CompositorEffect, subject: object
    ) -> Outcome[None]:
        """Checks stage borders over the prospective insertion without editing the scene."""
        match self.borders:
            case ():
                return Ok(None)
            case borders:

                def kinds(entries: Sequence[bpy.types.SceneCompositorEffect]) -> Iterator[Identifier]:
                    return (effect.kind for entry in entries if entry in marks for effect in (self.keyed.get(marks[entry].key),) if effect is not None)

                proposed = (*kinds(order[:at]), row.kind, *kinds(order[at:]))
                return accumulated(border.check(proposed, subject) for border in borders).map(lambda _: None)

    def position(self, order: Sequence[bpy.types.SceneCompositorEffect], marks: Mapping[bpy.types.SceneCompositorEffect, OwnershipTag], row: CompositorEffect) -> int:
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
        addon: Addon,
        scene: bpy.types.Scene,
        row: CompositorEffect,
        record: Entry,
        *,
        preview: Option[PreviewFrame] = NOTHING,
        rasters: Option[tuple[Raster, Raster]] = NOTHING,
        values: Mapping[Identifier, Value] = MappingProxyType({}),
    ) -> Outcome[bpy.types.SceneCompositorEffect]:
        """Places an entry with initial inputs at its rank, in the place of the one that holds an exclusive rank.

        Returns:
            The entry of the effect. The same effect in its rank takes the record. Another one goes, and leaves its position, flags, blend, masks and the keyframes on them.
        """
        order, marks = tuple(scene.compositor_effects), dict(marked(addon, scene))
        rival = next((Owned(entry=entry, row=other) for entry, mark in marks.items() if (other := self.keyed.get(mark.key)) is not None and self.rivals(row, other)), None)

        def installed(index: int, held: Entry, rollback: ExitStack) -> Outcome[bpy.types.SceneCompositorEffect]:
            return (
                row
                .appended(addon, scene, held, preview=preview, rasters=rasters, at=Some(index), scope=rollback)
                .bind(lambda entry: entered(addon, entry, values).map(lambda _: entry) if values else Ok(entry))
                .bind(lambda entry: scene_settings.hold(addon, scene, row.kind, row.holds, scope=rollback).map(lambda _: entry))
            )

        with ExitStack() as rollback:
            match rival:
                case None:
                    at = self.position(order, marks, row)
                    with keeping_active(scene):
                        return commit(self.check_position(order, marks, at, row, row.title).bind(lambda _: installed(at, record, rollback)), rollback)
                case Owned(entry=entry, row=held) if held.kind == row.kind:
                    return commit(row.write(addon, scene, entry, record, scope=rollback).bind(lambda _: entered(addon, entry, values) if values else Ok(False)).map(lambda _: entry), rollback)
                case Owned(entry=entry, row=held):
                    return commit(
                        held
                        .structure(addon, entry)
                        .map(lambda prior: record if record.blend.masks else msgspec.structs.replace(record, blend=prior.blend))
                        .bind(lambda wanted: installed(order.index(entry), wanted, rollback))
                        .bind(lambda made: Ok(made) if record.blend.masks or Mix.REPLACE in {row.mix, held.mix} else taken_over(addon, entry, made))
                        .bind(lambda made: Enabled.write(made, Enabled.read(entry)).map(lambda _: made))
                        .bind(lambda made: self.removed(addon, scene, entry.name).map(lambda _: made)),
                        rollback,
                    )

    def assigned(self, addon: Addon, scene: bpy.types.Scene, record: CompositorRecord) -> Outcome[bpy.types.SceneCompositorEffect]:
        """Writes the earliest entry of the record's type or places a new one."""

        def assigned_row(row: CompositorEffect) -> Outcome[bpy.types.SceneCompositorEffect]:
            return (
                option
                .of_optional(next(row.entries(addon, scene), None))
                .map(lambda entry: row.revised(addon, scene, entry, lambda _: Ok(record)).map(lambda _: entry))
                .default_with(lambda: self.placed(addon, scene, row, Entry(record)))
            )

        return self.offering(type(record)).bind(assigned_row)

    def moved(self, addon: Addon, scene: bpy.types.Scene, name: str, toward: Option[Toward]) -> Outcome[bool]:
        """Moves named owned entry one step or into its rank, refusing moves that cross any declared `StageBorder`."""

        def moved_entry(held: Owned) -> Outcome[bool]:
            order = tuple(scene.compositor_effects)
            marks = dict(marked(addon, scene))
            others = tuple(entry for entry in order if entry != held.entry)
            at = toward.map(lambda step: step.stepped(order.index(held.entry), len(order))).default_with(lambda: self.position(others, marks, held.row))
            return self.check_position(others, marks, at, held.row, held.entry.name).bind(lambda _: move_effect(scene, held.entry, at))

        return self.found(addon, scene, name).bind(moved_entry)

    def removed(self, addon: Addon, scene: bpy.types.Scene, name: str) -> Outcome[None]:
        """Removes owned entry, unused groups, and last-entry holds."""

        def removed_entry(held: Owned) -> Outcome[None]:
            row = held.row
            with keeping_active(scene), ExitStack() as rollback:
                released = Ok(None) if any(entry != held.entry for entry in row.entries(addon, scene)) else self.release(addon, scene, row, scope=rollback)
                removed = commit(released.bind(lambda _: remove_effect(scene, held.entry)), rollback)
                return removed.bind(lambda _: accumulated(owner.remove(addon.manifest.id, unused=True) for owner in row.ownerships)).map(lambda _: None)

        return self.found(addon, scene, name).bind(removed_entry)

    # --- [RECONCILIATION]

    def release(self, addon: Addon, scene: bpy.types.Scene, row: CompositorEffect, *, scope: ExitStack | None = None) -> Outcome[None]:
        """Restores held scene settings and prior camera values left unchanged, reapplying camera holds of remaining effects."""
        with ExitStack() as rollback:
            released = scene_settings.release(addon, scene, row.kind, scope=rollback)
            camera_values = (
                released.bind(lambda _: views.released(addon.manifest.id, scope=rollback, report=addon.log.faults)).bind(
                    lambda _: accumulated(
                        views.required(offered.holds.cameras, target, addon.manifest.id, scope=rollback, report=addon.log.faults)
                        for target in bpy.data.scenes
                        for offered in self.held(addon, target)
                        if (target, offered.kind) != (scene, row.kind)
                    ).map(lambda _: None)
                )
                if row.holds.cameras.tree.rows
                else released
            )
            return commit(camera_values, rollback, scope)

    def refreshed(self, addon: Addon, scene: bpy.types.Scene) -> Outcome[bool]:
        """Separates per-entry groups, places missing pinned entries, and releases stale holds, answering whether an entry changed."""

        def separated(entry: bpy.types.SceneCompositorEffect, owner: Ownership[bpy.types.NodeTree], group: bpy.types.NodeTree) -> Outcome[bool]:
            with ExitStack() as rollback:

                def placed(copy: bpy.types.NodeTree, values: Snapshot) -> Outcome[bool]:
                    rollback.callback(lambda: addon.log.faults(write(entry, {"node_group": group}).bind(lambda _: restored(addon, entry, values))))
                    return write(entry, {"node_group": copy}).bind(lambda _: restored(addon, entry, values)).map(lambda _: True)

                return commit(
                    combined(typed(bpy.types.NodeTree, group, group.copy()).bind(lambda copied: owner.adopt(addon.manifest.id, copied, source=scene, scope=rollback)), captured(addon, entry)).bind(
                        placed
                    ),
                    rollback,
                )

        def placed_pinned(pinned: Pinned, group: bpy.types.CompositorNodeTree) -> Outcome[bool]:
            with keeping_active(scene), ExitStack() as rollback:
                at = 0 if pinned.edge is StackEnd.HEAD else None
                return commit(add_effect(scene, group, name=pinned.named, index=at, enables=pinned.enables, scope=rollback).map(lambda _: True), rollback)

        held = tuple((entry, mark, row) for entry, mark in marked(addon, scene) for row in option.of_optional(self.keyed.get(mark.key)).to_list())
        personal = tuple((entry, owner, group) for entry, mark, row in held for owner in (row.ownerships[1],) if mark.key == owner.key for group in option.of_optional(entry.node_group).to_list())
        keeper = {group.session_uid: entry for entry, _, group in reversed(personal)}
        absent = (
            (pinned, groups[0])
            for pinned in self.pinned
            for groups in (tuple(group for group, mark in pinned.ownership.blocks(addon.manifest.id) if mark.source == scene),)
            if groups and not any(entry.node_group in groups for entry in scene.compositor_effects)
        )
        steps = chain((partial(separated, entry, owner, group) for entry, owner, group in personal if keeper[group.session_uid] != entry), (partial(placed_pinned, *row) for row in absent))
        return reduce(lambda state, step: state.bind(lambda changed: step().map(lambda wrote: changed | wrote)), steps, Ok(False)).bind(
            lambda changed: (
                scene_settings
                .holding(addon, scene)
                .bind(lambda pair: accumulated(self.release(addon, scene, row) for row in self.rows if row.kind in pair[1].default_value({}) if next(row.entries(addon, scene), None) is None))
                .map(lambda _: changed)
            )
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def taken_over(addon: Addon, prior: bpy.types.SceneCompositorEffect, entry: bpy.types.SceneCompositorEffect, /) -> Outcome[bpy.types.SceneCompositorEffect]:
    """Gives an entry the blend and mask values of another, with the keyframes and drivers on them."""

    def animated(keys: tuple[Identifier, ...]) -> Outcome[None]:
        return accumulated(combined(entry_input(addon, prior, key), entry_input(addon, entry, key)).bind(copy_animation) for key in keys).map(lambda _: None)

    return captured(addon, prior, BLEND).bind(lambda values: restored(addon, entry, values).bind(lambda _: animated(tuple(valued(values))))).map(lambda _: entry)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectCatalog", "Owned", "Phase", "StageBorder"]
