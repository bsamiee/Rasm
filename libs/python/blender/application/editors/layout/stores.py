"""Attached form histories, clipboard operations, and preset application."""

from collections.abc import Callable, Mapping
import datetime
from functools import cached_property, partial
from types import MappingProxyType

import bpy
from expression import NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq

from rasm.addons.addon import Addon
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, OperatorType
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.addons.settings.definitions import property_definitions
from rasm.addons.settings.presets import Preset
from rasm.datablocks.ids.scopes import Scoped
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
    retention: Option[Callable[[Addon], Outcome[Retention]]] = NOTHING
    presets: Option[Preset[Snapshot]] = NOTHING
    scope: Option[Scoped[PropertyOwner]] = NOTHING
    fields: Mapping[str, Replacement] = MappingProxyType({})

    @property
    def panel(self) -> Identifier:
        """Key of the values popover."""
        return f"{self.attachment.key}_values"

    def listing(self, addon: Addon) -> Outcome[Option[Listing[Snapshot]]]:
        """Preset catalog over the host the context pointer names, matching presets directly via `Descriptor.read` + `Descriptor.equal`."""

        def match_presets(attached: Attached[bpy.types.PropertyGroup], context: bpy.types.Context, values: tuple[Snapshot, ...]) -> Outcome[tuple[bool, ...]]:
            def checked(host: PropertyOwner) -> Outcome[tuple[bool, ...]]:
                group = attached.struct(host)
                return attached.excluded(host, incoming=values).bind(lambda kept: accumulated(snapshot_matches(group, value, kept) for value in values))

            return hosted(attached, context).bind(checked)

        return self.attachment.bound(addon).map(
            lambda attached: self.presets.map(
                lambda preset: Listing(
                    preset=preset,
                    current=lambda context: hosted(attached, context).bind(attached.preset),
                    matches=partial(match_presets, attached),
                    applied=lambda context, value: self._recorded(addon, context, lambda held, host: held.applied(host, value).map(lambda wrote: Some(Finished()).filter(lambda _: wrote))),
                )
            )
        )

    # --- [COMMANDS]

    @cached_property
    def commands(self) -> Mapping[StoreCommand, OperatorType]:
        """Command operators over the attachment key."""
        stem, form = self.attachment.key, self.attachment.form

        def locked() -> type[FieldLock]:
            field = bpy.props.EnumProperty(name="Member", description="Member to lock or unlock", items=tuple((name, name, "") for name in property_definitions(form)), options={"HIDDEN"})
            return type(f"{form.__name__}Lock", (FieldLock,), {"__annotations__": {"field": field}})

        locking = self.presets.map(lambda _: {StoreCommand.LOCK: StoreCommand.LOCK.command(stem, locked(), self.lock_value)}).default_value(dict[StoreCommand, OperatorType]())
        return MappingProxyType({
            StoreCommand.RESET: StoreCommand.RESET.command(stem, None, self.reset_values),
            StoreCommand.COPY: StoreCommand.COPY.command(stem, None, self.copy_values),
            StoreCommand.PASTE: StoreCommand.PASTE.command(stem, None, self.paste_values),
            StoreCommand.RESTORE: StoreCommand.RESTORE.command(stem, Offset, self.restore_values),
            StoreCommand.FORGET: StoreCommand.FORGET.command(stem, Offset, self.forget_values),
            **locking,
        })

    def reset_values(self, call: Call) -> Outcome[OperatorResult]:
        """Unsets explicitly set editable form members and runs their updates."""
        inherited = bpy.types.PropertyGroup.bl_rna.properties

        def reset(attached: Attached[bpy.types.PropertyGroup], host: PropertyOwner) -> Outcome[Option[Finished]]:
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
            return Ok(Some(Finished()) if held else NOTHING)

        return self._recorded(call.addon, call.context, reset)

    def copy_values(self, call: Call) -> Outcome[OperatorResult]:
        """Copies the values to the clipboard."""
        return (
            combined(self._held(call.addon, call.context).bind(lambda held: Snapshot.capture(held[0].struct(held[1]))), context_member(call.context, bpy.types.WindowManager))
            .map(lambda snapshot, window_manager: snapshot.copied(window_manager))
            .map(lambda _: Finished())
        )

    def paste_values(self, call: Call) -> Outcome[OperatorResult]:
        """Pastes clipboard values over every scope owner, the host alone while no scope is stated."""
        context = call.context

        def pasted(attached: Attached[bpy.types.PropertyGroup], host: PropertyOwner) -> Outcome[Option[Finished]]:
            return (
                combined(self.scope.map(lambda scope: scope.owners(context)).default_value(Ok((host,))), context_member(context, bpy.types.WindowManager))
                .bind(lambda owners, window_manager: Snapshot.pasted(window_manager, tuple(map(attached.struct, owners))))
                .map(lambda outcomes: Some(Finished()).filter(lambda _: any(outcome.written for outcome in outcomes)))
            )

        return self._recorded(call.addon, context, pasted)

    def restore_values(self, call: Call[Offset]) -> Outcome[OperatorResult]:
        """Restores the value set the offset names in history, older ones positive."""
        return (
            combined(self._held(call.addon, call.context), self._kept(call.addon))
            .bind(lambda held, kept: held[0].stepped(held[1], call.properties.offset, datetime.datetime.now(datetime.UTC), kept))
            .map(concluded)
        )

    def forget_values(self, call: Call[Offset]) -> Outcome[OperatorResult]:
        """Removes a value set from history."""
        return self._held(call.addon, call.context).bind(lambda held: held[0].forgotten(held[1], call.properties.offset)).map(concluded)

    def lock_value(self, call: Call[FieldLock]) -> Outcome[OperatorResult]:
        """Keeps the member's value when presets apply."""
        return self._held(call.addon, call.context).bind(lambda held: held[0].toggled(held[1], call.properties.field)).map(lambda _: Finished())

    def _held(self, addon: Addon, context: bpy.types.Context) -> Outcome[tuple[Attached[bpy.types.PropertyGroup], PropertyOwner]]:
        """Binds the attachment and reads the host the context pointer names."""
        return self.attachment.bound(addon).bind(lambda attached: hosted(attached, context).map(lambda host: (attached, host)))

    def _kept(self, addon: Addon) -> Outcome[Retention]:
        """History retention the store reads, the default while it states none."""
        return self.retention.map(lambda read: read(addon)).default_with(lambda: Ok(Retention()))

    def _recorded(self, addon: Addon, context: bpy.types.Context, write: Callable[[Attached[bpy.types.PropertyGroup], PropertyOwner], Outcome[Option[Finished]]]) -> Outcome[OperatorResult]:
        """Runs an edit, adding the prior value set to history when it changes a value."""
        return (
            combined(self._held(addon, context), self._kept(addon))
            .bind(lambda held, kept: held[0].recorded(held[1], lambda: write(*held), datetime.datetime.now(datetime.UTC), kept))
            .map(lambda change: change.default_value(Cancelled(reason="No value changed")))
        )

    # --- [DRAWING]

    def drawn(self, addon: Addon, /) -> Outcome[RowDraw]:
        """Realizes the preset catalog, member locks, clipboard and history steps, and one restore and forget row per history entry."""
        commands = self.commands
        lines = realized(
            (
                Layout(container=Some(aligned), rows=tuple(OperatorButton(target=commands[command]) for command in (StoreCommand.COPY, StoreCommand.PASTE))),
                Layout(container=Some(aligned), rows=steps(commands[StoreCommand.RESTORE], 1)),
            ),
            addon,
        )
        listing = self.listing(addon).bind(lambda found: realized(found.to_list(), addon))
        return combined(self.attachment.bound(addon), listing, lines).map(partial(partial, self.shown, addon))

    def shown(self, addon: Addon, attached: Attached[bpy.types.PropertyGroup], listing: RowDraw, lines: RowDraw, layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context) -> None:
        """Draws cached preset catalog, cached locks, clipboard/history buttons, and cached history entries without per-redraw MsgPack decode."""
        commands, found = self.commands, hosted(attached, context)
        listing(layout, holder, context)

        def drawn_locks(host: PropertyOwner, lock: OperatorType) -> None:
            kept, group, declared = attached.locks(host), attached.struct(host), property_definitions(attached.form)
            locks = addon.log.to_option(kept).default_value(frozenset())

            def drawn_lock(prop: bpy.types.Property) -> None:
                keywords: Keywords = {"text": prop.name, "text_ctxt": prop.translation_context, "icon": "LOCKED" if prop.identifier in locks else "UNLOCKED"}
                addon.log.faults(operator_button(layout, addon, OperatorCall(lock, {"field": prop.identifier}), keywords))

            seq.iter(drawn_lock)(prop for prop in rna_definition(group).properties if prop.identifier in declared)

        seq.iter(lambda draw: draw())(partial(drawn_locks, host, lock) for host in found.to_option().to_list() if (lock := commands.get(StoreCommand.LOCK)) is not None)
        layout.separator()
        lines(layout, holder, context)
        entries = (
            addon.log
            .to_option(found.bind(attached.history))
            .map(lambda value: (*((index, entry.moment) for index, entry in enumerate(value.past, 1)), *((-index, entry.moment) for index, entry in enumerate(value.future, 1))))
            .default_value(())
        )

        def drawn_history(entry: tuple[int, datetime.datetime]) -> None:
            offset, moment = entry
            line, chosen = layout.row(align=True), {"offset": offset}
            addon.log.faults(
                combined(
                    operator_button(
                        line, addon, OperatorCall(commands[StoreCommand.RESTORE], chosen), {"text": f"{moment.astimezone():%X}", "translate": False, "icon": "BACK" if offset > 0 else "FORWARD"}
                    ),
                    operator_button(line, addon, OperatorCall(commands[StoreCommand.FORGET], chosen), {"text": "", "icon": "X"}),
                ).outcome
            )

        seq.iter(drawn_history)(entries)

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attachment the store binds."""
        return (self.attachment,)

    def declarations(self, addon: Addon, /) -> Outcome[Declarations]:
        """Acquires the command operators and the preset catalog over the bound attachment."""
        return self.listing(addon).map(lambda listing: (*self.commands.values(), *listing.to_list()))


# --- [OPERATIONS] -----------------------------------------------------------------------


def hosted(attached: Attached[bpy.types.PropertyGroup], context: bpy.types.Context) -> Outcome[PropertyOwner]:
    """Returns the host of the attachment's owner type a layout's context pointer names, absent fault when unset."""
    return option.of_optional(try_downcast(attached.owner, getattr(context, attached.name, None))).to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member=attached.name))


def concluded[V](change: Option[V]) -> OperatorResult:
    """Done for a history move, unchanged past either end."""
    return change.map(lambda _: Finished()).default_value(Cancelled(reason="No history entry at offset"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FieldLock", "Replacement", "Store"]
