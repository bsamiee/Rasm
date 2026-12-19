"""Attached form histories, clipboard operations, and preset application."""

from collections.abc import Callable, Generator, Mapping
import datetime
from functools import cached_property, partial
from types import MappingProxyType

import bpy
from expression import NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq

from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, paired, Reason
from rasm.records.fields import Retention

from ...commands.operators import Answer, Call, Command, Done, Empty, Unchanged
from ...commands.placements import Placement
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Declaration
from ...data.rna.conditions import Scoped
from ...data.rna.descriptors import Descriptor
from ...data.rna.paths import rna_definition, RnaPath, rooted, Struct
from ...data.rna.properties import annotated
from ...data.rna.snapshots import Snapshot
from ...settings.attachments import Attached, Attachment
from ...settings.presets import Preset
from ...settings.storage import Host
from .members import Member
from .presets import Listing, Offset, snapshot_matches, steps, StoreCommand
from .rows import ConditionalRow, Keywords, operator_button, OperatorButton, realized, RowContent, RowDraw

# --- [TYPES] ----------------------------------------------------------------------------

type Replacement = Callable[[Member], RowContent]

# --- [MODELS] ---------------------------------------------------------------------------


class Lock(bpy.types.PropertyGroup):
    """Member a lock button names, each store declaring the enum of its own form members in a subclass."""

    field: str


class Store(ConditionalRow, frozen=True, kw_only=True, dict=True):
    """Value sets of an attached form group held as cached snapshots, drawn as the values popover with zero 60Hz `Snapshot.capture`."""

    # --- [STATE]

    attachment: Attachment[bpy.types.PropertyGroup]
    host: Option[Member] = NOTHING
    retention: Option[Callable[[Identity], Outcome[Retention]]] = NOTHING
    presets: Option[Preset[Snapshot]] = NOTHING
    scope: Option[Scoped[Host]] = NOTHING
    fields: Mapping[str, Replacement] = MappingProxyType({})

    @property
    def panel(self) -> Key:
        """Key of the values popover."""
        return f"{self.attachment.key}_values"

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attachment the store binds."""
        return (self.attachment,)

    def listing(self, identity: Identity) -> Outcome[Option[Listing[Snapshot]]]:
        """Preset catalog over the host the context pointer names, matching presets directly via `Descriptor.read` + `Descriptor.equal`."""

        def match_presets(attached: Attached[bpy.types.PropertyGroup], context: bpy.types.Context, values: tuple[Snapshot, ...]) -> Outcome[tuple[bool, ...]]:
            def checked(host: Host) -> Outcome[tuple[bool, ...]]:
                group = attached.struct(host)
                skipped = preset_skipped_paths(group)
                return attached.locks(host).map(lambda locks: skipped | frozenset((key,) for key in locks)).bind(lambda kept: accumulated(snapshot_matches(group, value, kept) for value in values))

            return hosted(attached, context).bind(checked)

        return self.attachment.bound(identity).map(
            lambda attached: self.presets.map(
                lambda preset: Listing(
                    preset=preset,
                    current=lambda context: hosted(attached, context).bind(attached.preset),
                    matches=partial(match_presets, attached),
                    applied=lambda context, value: self._recorded(identity, context, lambda held, host: held.applied(host, value).map(lambda wrote: Some(Done()).filter(lambda _: wrote))),
                )
            )
        )

    # --- [COMMANDS]

    @cached_property
    def commands(self) -> Mapping[StoreCommand, Command]:
        """Command operators over the attachment key."""
        stem, form = self.attachment.key, self.attachment.form

        def locked() -> type[Lock]:
            field = bpy.props.EnumProperty(name="Member", description="Member to lock or unlock", items=tuple((name, name, "") for name in annotated(form)), options={"HIDDEN"})
            return type(f"{form.__name__}Lock", (Lock,), {"__annotations__": {"field": field}})

        locking = self.presets.map(lambda _: {StoreCommand.LOCK: StoreCommand.LOCK.command(stem, locked(), self.lock_value)}).default_value(dict[StoreCommand, Command]())
        return MappingProxyType({
            StoreCommand.RESET: StoreCommand.RESET.command(stem, Empty, self.reset_values),
            StoreCommand.COPY: StoreCommand.COPY.command(stem, Empty, self.copy_values),
            StoreCommand.PASTE: StoreCommand.PASTE.command(stem, Empty, self.paste_values),
            StoreCommand.RESTORE: StoreCommand.RESTORE.command(stem, Offset, self.restore_values),
            StoreCommand.FORGET: StoreCommand.FORGET.command(stem, Offset, self.forget_values),
            **locking,
        })

    def reset_values(self, call: Call[Empty]) -> Outcome[Answer]:
        """Unsets explicitly set editable form members and runs their updates."""
        inherited = bpy.types.PropertyGroup.bl_rna.properties

        def reset(attached: Attached[bpy.types.PropertyGroup], host: Host) -> Outcome[Option[Done]]:
            group = attached.struct(host)
            held = tuple(
                prop.identifier
                for prop in rna_definition(group).properties
                if prop.identifier not in inherited and not group.is_property_readonly(prop.identifier) and group.is_property_set(prop.identifier)
            )

            def unset(identifier: str) -> None:
                group.property_unset(identifier)
                group.path_resolve(identifier, False).update()  # ruff: ignore[boolean-positional-value-in-call]

            seq.iter(unset)(held)
            return Ok(Some(Done()) if held else NOTHING)

        return self._recorded(call.identity, call.context, reset)

    def copy_values(self, call: Call[Empty]) -> Outcome[Answer]:
        """Copies the values to the clipboard."""
        return combined(
            lambda snapshot, window_manager: snapshot.copied(window_manager),
            self._held(call.identity, call.context).bind(lambda held: Snapshot.capture(held[0].struct(held[1]))),
            rooted(bpy.types.WindowManager, call.context),
        ).map(lambda _: Done())

    def paste_values(self, call: Call[Empty]) -> Outcome[Answer]:
        """Pastes clipboard values over every scope owner, the host alone while no scope is stated."""
        context = call.context

        def pasted(attached: Attached[bpy.types.PropertyGroup], host: Host) -> Outcome[Option[Done]]:
            return joined(
                lambda owners, window_manager: Snapshot.pasted(window_manager, tuple(map(attached.struct, owners))),
                self.scope.map(lambda scope: scope.owners(context)).default_value(Ok((host,))),
                rooted(bpy.types.WindowManager, context),
            ).map(lambda outcomes: Some(Done()).filter(lambda _: any(outcome.written for outcome in outcomes)))

        return self._recorded(call.identity, context, pasted)

    def restore_values(self, call: Call[Offset]) -> Outcome[Answer]:
        """Restores the value set the offset names in history, older ones positive."""
        return joined(
            lambda held, kept: held[0].stepped(held[1], call.properties.offset, datetime.datetime.now(datetime.UTC), kept), self._held(call.identity, call.context), self._kept(call.identity)
        ).map(concluded)

    def forget_values(self, call: Call[Offset]) -> Outcome[Answer]:
        """Removes a value set from history."""
        return self._held(call.identity, call.context).bind(lambda held: held[0].forgotten(held[1], call.properties.offset)).map(concluded)

    def lock_value(self, call: Call[Lock]) -> Outcome[Answer]:
        """Keeps the member's value when presets apply."""
        return self._held(call.identity, call.context).bind(lambda held: held[0].toggled(held[1], call.properties.field)).map(lambda _: Done())

    # --- [STEPS]

    def _held(self, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[Attached[bpy.types.PropertyGroup], Host]]:
        """Binds the attachment and reads the host the context pointer names."""
        return self.attachment.bound(identity).bind(lambda attached: hosted(attached, context).map(lambda host: (attached, host)))

    def _kept(self, identity: Identity) -> Outcome[Retention]:
        """History retention the store reads, the default while it states none."""
        return self.retention.map(lambda read: read(identity)).default_with(lambda: Ok(Retention()))

    def _recorded(self, identity: Identity, context: bpy.types.Context, write: Callable[[Attached[bpy.types.PropertyGroup], Host], Outcome[Option[Done]]]) -> Outcome[Answer]:
        """Runs an edit, adding the prior value set to history when it changes a value."""
        return joined(lambda held, kept: held[0].recorded(held[1], lambda: write(*held), datetime.datetime.now(datetime.UTC), kept), self._held(identity, context), self._kept(identity)).map(
            lambda change: change.default_value(Unchanged(reason="No value changed"))
        )

    # --- [DRAWING]

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Realizes the preset catalog, member locks, clipboard and history steps, and one restore and forget row per history entry."""
        commands = self.commands
        lines = accumulated(
            realized(buttons, identity)
            for buttons in (tuple(OperatorButton(target=commands[command]) for command in (StoreCommand.COPY, StoreCommand.PASTE)), steps(commands[StoreCommand.RESTORE], 1))
        )
        listing = self.listing(identity).bind(lambda found: found.map(lambda held: realized((held,), identity).map(Some)).default_value(Ok(NOTHING)))
        return combined(partial(partial, self.shown, identity), self.attachment.bound(identity), listing, lines)

    def shown(
        self,
        identity: Identity,
        attached: Attached[bpy.types.PropertyGroup],
        listing: Option[RowDraw],
        lines: tuple[RowDraw, ...],
        layout: bpy.types.UILayout,
        holder: Struct,
        context: bpy.types.Context,
    ) -> None:
        """Draws cached preset catalog, cached locks, clipboard/history buttons, and cached history entries without per-redraw MsgPack decode."""
        commands, found = self.commands, hosted(attached, context)
        seq.iter(lambda draw: draw(layout, holder, context))(listing.to_list())

        def drawn_locks(host: Host, lock: Command) -> None:
            kept, group, declared = attached.locks(host), attached.struct(host), annotated(attached.form)
            locks = identity.telemetry.settled(kept).default_value(frozenset())

            def drawn_lock(prop: bpy.types.Property) -> None:
                keywords: Keywords = {"text": prop.name, "text_ctxt": prop.translation_context, "icon": "LOCKED" if prop.identifier in locks else "UNLOCKED"}
                identity.telemetry.faulted(operator_button(layout, identity, Placement(lock, {"field": prop.identifier}), keywords))

            seq.iter(drawn_lock)(prop for prop in rna_definition(group).properties if prop.identifier in declared)

        seq.iter(lambda draw: draw())(partial(drawn_locks, host, lock) for host in found.to_option().to_list() if (lock := commands.get(StoreCommand.LOCK)) is not None)
        layout.separator()
        seq.iter(lambda draw: draw(layout.row(align=True), holder, context))(lines)
        entries = (
            identity.telemetry
            .settled(found.bind(attached.history))
            .map(lambda value: (*((index, entry.moment) for index, entry in enumerate(value.past, 1)), *((-index, entry.moment) for index, entry in enumerate(value.future, 1))))
            .default_value(())
        )

        def drawn_history(entry: tuple[int, datetime.datetime]) -> None:
            offset, moment = entry
            line, chosen = layout.row(align=True), {"offset": offset}
            identity.telemetry.faulted(
                paired(
                    operator_button(
                        line, identity, Placement(commands[StoreCommand.RESTORE], chosen), {"text": f"{moment.astimezone():%X}", "translate": False, "icon": "BACK" if offset > 0 else "FORWARD"}
                    ),
                    operator_button(line, identity, Placement(commands[StoreCommand.FORGET], chosen), {"text": "", "icon": "X"}),
                )
            )

        seq.iter(drawn_history)(entries)

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity, /) -> Outcome[Acquisitions]:
        """Acquires the command operators and the preset catalog over the bound attachment."""
        return self.listing(identity).map(lambda listing: (*self.commands.values(), *listing.to_list()))


# --- [OPERATIONS] -----------------------------------------------------------------------


def preset_skipped_paths(struct: Struct) -> frozenset[RnaPath]:
    """Returns paths skipped in presets (`is_skip_preset`) across nested property groups."""

    def paths(owner: Struct, prefix: RnaPath) -> Generator[RnaPath]:
        members = tuple((descriptor.prop, (*prefix, descriptor.prop.identifier)) for descriptor in Descriptor.saved(owner))
        yield from (slot for prop, slot in members if prop.is_skip_preset)
        yield from (
            nested
            for prop, slot in members
            if isinstance(prop, bpy.types.PointerProperty)
            for group in (getattr(owner, prop.identifier),)
            if isinstance(group, bpy.types.PropertyGroup)
            for nested in paths(group, slot)
        )

    return frozenset(paths(struct, ()))


def hosted(attached: Attached[bpy.types.PropertyGroup], context: bpy.types.Context) -> Outcome[Host]:
    """Returns the host of the attachment's owner type a layout's context pointer names, absent fault when unset."""
    return option.of_optional(try_downcast(attached.owner, getattr(context, attached.name, None))).to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member=attached.name))


def concluded[V](change: Option[V]) -> Answer:
    """Done for a history move, unchanged past either end."""
    return change.map(lambda _: Done()).default_value(Unchanged(reason="No history entry at offset"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Replacement", "Store"]
