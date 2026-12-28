"""Attached form histories, clipboard operations, and preset application."""

from collections.abc import Callable, Mapping
import datetime
from functools import cached_property, partial
from types import MappingProxyType

import bpy
from expression import NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Command, Empty
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Answer, Done, Unchanged
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.addons.settings.presets import Preset
from rasm.datablocks.ids.scopes import Scoped
from rasm.datablocks.rna.definitions import annotated
from rasm.datablocks.rna.structs import BpyStruct, context_member, resolve_path, rna_definition
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import PropertyOwner
from rasm.editors.layout.buttons import operator_button, OperatorButton
from rasm.editors.layout.containers import aligned
from rasm.editors.layout.members import Member
from rasm.editors.layout.presets import Listing, Offset, snapshot_matches, steps, StoreCommand
from rasm.editors.layout.rows import ConditionalRow, Keywords, Layout, realized, RowContent, RowDraw
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.history import Retention

# --- [TYPES] ----------------------------------------------------------------------------

type Replacement = Callable[[Member], RowContent]


class FieldLock(bpy.types.PropertyGroup):
    """Member a lock button names, each store declaring the enum of its own form members in a subclass."""

    field: str


class Store(ConditionalRow, frozen=True, kw_only=True, dict=True):
    """Value sets of an attached form group held as cached snapshots, drawn as the values popover with zero 60Hz `Snapshot.capture`."""

    attachment: Attachment[bpy.types.PropertyGroup]
    host: Option[Member] = NOTHING
    retention: Option[Callable[[Identity], Outcome[Retention]]] = NOTHING
    presets: Option[Preset[Snapshot]] = NOTHING
    scope: Option[Scoped[PropertyOwner]] = NOTHING
    fields: Mapping[str, Replacement] = MappingProxyType({})

    @property
    def panel(self) -> Identifier:
        """Key of the values popover."""
        return f"{self.attachment.key}_values"

    def listing(self, identity: Identity) -> Outcome[Option[Listing[Snapshot]]]:
        """Preset catalog over the host the context pointer names, matching presets directly via `Descriptor.read` + `Descriptor.equal`."""

        def match_presets(attached: Attached[bpy.types.PropertyGroup], context: bpy.types.Context, values: tuple[Snapshot, ...]) -> Outcome[tuple[bool, ...]]:
            def checked(host: PropertyOwner) -> Outcome[tuple[bool, ...]]:
                group = attached.struct(host)
                return attached.excluded(host, incoming=values).bind(lambda kept: accumulated(snapshot_matches(group, value, kept) for value in values))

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

        def locked() -> type[FieldLock]:
            field = bpy.props.EnumProperty(name="Member", description="Member to lock or unlock", items=tuple((name, name, "") for name in annotated(form)), options={"HIDDEN"})
            return type(f"{form.__name__}Lock", (FieldLock,), {"__annotations__": {"field": field}})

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

        def reset(attached: Attached[bpy.types.PropertyGroup], host: PropertyOwner) -> Outcome[Option[Done]]:
            group = attached.struct(host)
            held = tuple(
                prop.identifier
                for prop in rna_definition(group).properties
                if prop.identifier not in inherited and not group.is_property_readonly(prop.identifier) and group.is_property_set(prop.identifier)
            )

            def unset(identifier: str) -> None:
                group.property_unset(identifier)
                match resolve_path(group, (identifier,)):
                    case bpy.types.bpy_prop() as member:
                        member.update()
                    case other:
                        raise TypeError(other)

            seq.iter(unset)(held)
            return Ok(Some(Done()) if held else NOTHING)

        return self._recorded(call.identity, call.context, reset)

    def copy_values(self, call: Call[Empty]) -> Outcome[Answer]:
        """Copies the values to the clipboard."""
        return (
            combined(self._held(call.identity, call.context).bind(lambda held: Snapshot.capture(held[0].struct(held[1]))), context_member(call.context, bpy.types.WindowManager))
            .map(lambda snapshot, window_manager: snapshot.copied(window_manager))
            .map(lambda _: Done())
        )

    def paste_values(self, call: Call[Empty]) -> Outcome[Answer]:
        """Pastes clipboard values over every scope owner, the host alone while no scope is stated."""
        context = call.context

        def pasted(attached: Attached[bpy.types.PropertyGroup], host: PropertyOwner) -> Outcome[Option[Done]]:
            return (
                combined(self.scope.map(lambda scope: scope.owners(context)).default_value(Ok((host,))), context_member(context, bpy.types.WindowManager))
                .bind(lambda owners, window_manager: Snapshot.pasted(window_manager, tuple(map(attached.struct, owners))))
                .map(lambda outcomes: Some(Done()).filter(lambda _: any(outcome.written for outcome in outcomes)))
            )

        return self._recorded(call.identity, context, pasted)

    def restore_values(self, call: Call[Offset]) -> Outcome[Answer]:
        """Restores the value set the offset names in history, older ones positive."""
        return (
            combined(self._held(call.identity, call.context), self._kept(call.identity))
            .bind(lambda held, kept: held[0].stepped(held[1], call.properties.offset, datetime.datetime.now(datetime.UTC), kept))
            .map(concluded)
        )

    def forget_values(self, call: Call[Offset]) -> Outcome[Answer]:
        """Removes a value set from history."""
        return self._held(call.identity, call.context).bind(lambda held: held[0].forgotten(held[1], call.properties.offset)).map(concluded)

    def lock_value(self, call: Call[FieldLock]) -> Outcome[Answer]:
        """Keeps the member's value when presets apply."""
        return self._held(call.identity, call.context).bind(lambda held: held[0].toggled(held[1], call.properties.field)).map(lambda _: Done())

    def _held(self, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[Attached[bpy.types.PropertyGroup], PropertyOwner]]:
        """Binds the attachment and reads the host the context pointer names."""
        return self.attachment.bound(identity).bind(lambda attached: hosted(attached, context).map(lambda host: (attached, host)))

    def _kept(self, identity: Identity) -> Outcome[Retention]:
        """History retention the store reads, the default while it states none."""
        return self.retention.map(lambda read: read(identity)).default_with(lambda: Ok(Retention()))

    def _recorded(self, identity: Identity, context: bpy.types.Context, write: Callable[[Attached[bpy.types.PropertyGroup], PropertyOwner], Outcome[Option[Done]]]) -> Outcome[Answer]:
        """Runs an edit, adding the prior value set to history when it changes a value."""
        return (
            combined(self._held(identity, context), self._kept(identity))
            .bind(lambda held, kept: held[0].recorded(held[1], lambda: write(*held), datetime.datetime.now(datetime.UTC), kept))
            .map(lambda change: change.default_value(Unchanged(reason="No value changed")))
        )

    # --- [DRAWING]

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Realizes the preset catalog, member locks, clipboard and history steps, and one restore and forget row per history entry."""
        commands = self.commands
        lines = realized(
            (
                Layout(container=Some(aligned), rows=tuple(OperatorButton(target=commands[command]) for command in (StoreCommand.COPY, StoreCommand.PASTE))),
                Layout(container=Some(aligned), rows=steps(commands[StoreCommand.RESTORE], 1)),
            ),
            identity,
        )
        listing = self.listing(identity).bind(lambda found: realized(found.to_list(), identity))
        return combined(self.attachment.bound(identity), listing, lines).map(partial(partial, self.shown, identity))

    def shown(
        self, identity: Identity, attached: Attached[bpy.types.PropertyGroup], listing: RowDraw, lines: RowDraw, layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context
    ) -> None:
        """Draws cached preset catalog, cached locks, clipboard/history buttons, and cached history entries without per-redraw MsgPack decode."""
        commands, found = self.commands, hosted(attached, context)
        listing(layout, holder, context)

        def drawn_locks(host: PropertyOwner, lock: Command) -> None:
            kept, group, declared = attached.locks(host), attached.struct(host), annotated(attached.form)
            locks = identity.telemetry.settled(kept).default_value(frozenset())

            def drawn_lock(prop: bpy.types.Property) -> None:
                keywords: Keywords = {"text": prop.name, "text_ctxt": prop.translation_context, "icon": "LOCKED" if prop.identifier in locks else "UNLOCKED"}
                identity.telemetry.faulted(operator_button(layout, identity, Placement(lock, {"field": prop.identifier}), keywords))

            seq.iter(drawn_lock)(prop for prop in rna_definition(group).properties if prop.identifier in declared)

        seq.iter(lambda draw: draw())(partial(drawn_locks, host, lock) for host in found.to_option().to_list() if (lock := commands.get(StoreCommand.LOCK)) is not None)
        layout.separator()
        lines(layout, holder, context)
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
                combined(
                    operator_button(
                        line, identity, Placement(commands[StoreCommand.RESTORE], chosen), {"text": f"{moment.astimezone():%X}", "translate": False, "icon": "BACK" if offset > 0 else "FORWARD"}
                    ),
                    operator_button(line, identity, Placement(commands[StoreCommand.FORGET], chosen), {"text": "", "icon": "X"}),
                ).outcome
            )

        seq.iter(drawn_history)(entries)

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attachment the store binds."""
        return (self.attachment,)

    def acquisitions(self, identity: Identity, /) -> Outcome[Acquisitions]:
        """Acquires the command operators and the preset catalog over the bound attachment."""
        return self.listing(identity).map(lambda listing: (*self.commands.values(), *listing.to_list()))


# --- [OPERATIONS] -----------------------------------------------------------------------


def hosted(attached: Attached[bpy.types.PropertyGroup], context: bpy.types.Context) -> Outcome[PropertyOwner]:
    """Returns the host of the attachment's owner type a layout's context pointer names, absent fault when unset."""
    return option.of_optional(try_downcast(attached.owner, getattr(context, attached.name, None))).to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member=attached.name))


def concluded[V](change: Option[V]) -> Answer:
    """Done for a history move, unchanged past either end."""
    return change.map(lambda _: Done()).default_value(Unchanged(reason="No history entry at offset"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FieldLock", "Replacement", "Store"]
