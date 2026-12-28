"""Draw and edit the settings an extension keeps on Blender's data."""

from collections.abc import Callable, Generator, Mapping
from dataclasses import dataclass
import datetime
from functools import cached_property, partial
from types import MappingProxyType
from typing import Annotated

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec
import rna_prop_ui

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Draw, Empty, Operator
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Answer, Done, Unchanged
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import acquired_rows, Acquisitions, Declaration
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.addons.settings.presets import Preset
from rasm.datablocks.ids.scopes import Scoped
from rasm.datablocks.rna.definitions import annotated
from rasm.datablocks.rna.structs import BpyStruct, context_member, path_from_context, resolve_path, rna_definition
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import PropertyOwner
from rasm.editors.interface.buttons import Button
from rasm.editors.interface.data_paths import DataPath
from rasm.editors.interface.items import Content, drawing, Layout, separator
from rasm.editors.interface.lists import UIList
from rasm.editors.interface.panels import DEFAULT_CONTEXT, Panel, Popover
from rasm.editors.interface.presets import PresetList, settings_command, snapshot_matches, step_buttons, StepForm
from rasm.editors.interface.properties import Property
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.history import Retention

# --- [TYPES] ----------------------------------------------------------------------------

type HostReader = Callable[[bpy.types.Context, BpyStruct], Option[PropertyOwner]]


class FieldForm(bpy.types.PropertyGroup):
    """Property a lock button names."""

    field: Annotated[str, bpy.props.StringProperty(name="Property", description="Property to lock or unlock", options={"HIDDEN"})]


@dataclass(frozen=True, slots=True, kw_only=True)
class _FormCommands:
    reset: Operator[Empty]
    copy: Operator[Empty]
    paste: Operator[Empty]
    restore: Operator[StepForm]
    forget: Operator[StepForm]
    lock: Operator[FieldForm]

    def __iter__(self) -> Generator[Operator[Empty] | Operator[StepForm] | Operator[FieldForm]]:
        yield from (self.reset, self.copy, self.paste, self.restore, self.forget, self.lock)


class Form(msgspec.Struct, frozen=True, dict=True):
    """Every property of an attached form, nested groups as panels and collections as lists, with reset, history, clipboard and presets.

    The panel listing the form shows a reset button and a popover of the stored values in its header.
    `host` finds the data holding the form where neither the drawn data nor the context does. `scope` names the owners a paste reaches, and `controls` replaces the control of a property.
    """

    attachment: Attachment[bpy.types.PropertyGroup]
    host: DataPath | None = None
    presets: Preset[Snapshot] | None = None
    retention: Callable[[Identity], Outcome[Retention]] | None = None
    scope: Scoped[PropertyOwner] | None = None
    controls: Mapping[str, Callable[[DataPath], Content]] = MappingProxyType({})

    @property
    def values(self) -> Panel:
        """Popover of the presets, locks, clipboard and history."""
        description = "Copy values and restore earlier values" if self.presets is None else "Apply presets, lock properties, copy values, and restore earlier values"
        return Panel(key=f"{self.attachment.key}_values", title="Values", description=description, items=(_FormValues(self),), at=(Popover(),))

    @property
    def panel_header(self) -> "_FormHeader":
        """Buttons a panel listing the form draws in its header."""
        return _FormHeader(self)

    @cached_property
    def preset_list(self) -> PresetList[Snapshot] | None:
        """Presets of the form, their locks and skipped properties left alone."""

        def current(identity: Identity, context: bpy.types.Context) -> Outcome[Snapshot]:
            return self.held(identity, context).bind(lambda held: held[0].preset(held[1]))

        def matching(identity: Identity, context: bpy.types.Context, values: tuple[Snapshot, ...]) -> Outcome[tuple[bool, ...]]:
            def checked(attached: Attached[bpy.types.PropertyGroup], host: PropertyOwner) -> Outcome[tuple[bool, ...]]:
                group = attached.struct(host)
                return attached.excluded(host, incoming=values).bind(lambda kept: accumulated(snapshot_matches(group, value, kept) for value in values))

            return self.held(identity, context).bind(lambda held: checked(*held))

        def applied(identity: Identity, context: bpy.types.Context, value: Snapshot) -> Outcome[Answer]:
            return self._recorded(identity, context, lambda attached, host: attached.applied(host, value))

        return None if self.presets is None else PresetList(preset=self.presets, current=current, apply=applied, matches=matching)

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attached form, and the one the host is found through."""
        return (self.attachment, *(self.host.prerequisites if self.host is not None else ()))

    def acquisitions(self, identity: Identity, /) -> Outcome[Acquisitions]:
        """Acquires what the controls reach."""
        return self._fields(identity).map(acquired_rows)

    def _fields(self, identity: Identity, /) -> Outcome[tuple[Content, ...]]:
        return self.attachment.bound(identity).map(lambda attached: fields(attached.form, self.attachment.key, self.controls))

    # --- [DRAWING]

    def drawn(self, identity: Identity, /) -> Outcome[Draw[BpyStruct]]:
        """Resolves the form, its holder and its controls once."""

        def shown(
            attached: Attached[bpy.types.PropertyGroup], read: HostReader, draw: Draw[BpyStruct], layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, held: Identity
        ) -> None:
            seq.iter(lambda host: draw(layout, context, attached.struct(host), held))(read(context, data).to_list())

        controls = self._fields(identity).bind(partial(drawing, identity))
        return combined(self.attachment.bound(identity), self.host_reader(identity), controls).map(partial(partial, shown))

    def host_reader(self, identity: Identity, /) -> Outcome[HostReader]:
        """Returns the lookup of the data holding the form."""
        owner = self.attachment.owner

        def found(value: object) -> Option[PropertyOwner]:
            return Some(value) if isinstance(value, owner) else NOTHING

        if self.host is None:
            return Ok(lambda context, data: found(data).or_else_with(lambda: context_member(context, owner).to_option()))
        return self.host.resolved(identity).map(lambda path: lambda context, data: path.at(context, data).bind(lambda place: found(getattr(*place))))

    @property
    def pointer(self) -> str:
        """Context member the header hands the holder to its buttons and popover under."""
        return f"{self.attachment.key}_host"

    # --- [COMMANDS]

    @cached_property
    def commands(self) -> _FormCommands:
        """Operators over the stored values, one set per attachment key."""
        key = self.attachment.key
        return _FormCommands(
            reset=settings_command(f"reset_{key}", Empty, self._reset, icon="LOOP_BACK", undo=True),
            copy=settings_command(f"copy_{key}", Empty, self._copy, icon="COPYDOWN"),
            paste=settings_command(f"paste_{key}", Empty, self._paste, icon="PASTEDOWN", undo=True),
            restore=settings_command(f"restore_{key}", StepForm, self._restore, icon="RECOVER_LAST", undo=True),
            forget=settings_command(f"forget_{key}", StepForm, self._forget, icon="X", undo=True),
            lock=settings_command(f"lock_{key}", FieldForm, self._lock, icon="LOCKED", undo=True),
        )

    def held(self, identity: Identity, context: bpy.types.Context, /) -> Outcome[tuple[Attached[bpy.types.PropertyGroup], PropertyOwner]]:
        """Returns the form with the data a button or popover acts on."""

        def located(read: HostReader) -> Outcome[PropertyOwner]:
            pointer = getattr(context, self.pointer, None)
            host = Some(pointer) if isinstance(pointer, self.attachment.owner) else read(context, context)
            return host.to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member=self.attachment.owner))

        return combined(self.attachment.bound(identity), self.host_reader(identity).bind(located)).outcome

    def _kept(self, identity: Identity, /) -> Outcome[Retention]:
        return Ok(Retention()) if self.retention is None else self.retention(identity)

    def _recorded(self, identity: Identity, context: bpy.types.Context, write: Callable[[Attached[bpy.types.PropertyGroup], PropertyOwner], Outcome[bool]], /) -> Outcome[Answer]:
        """Runs an edit, keeping the values before it when it changes one."""

        def edited(held: tuple[Attached[bpy.types.PropertyGroup], PropertyOwner], kept: Retention) -> Outcome[Option[Done]]:
            attached, host = held
            return attached.recorded(host, lambda: write(attached, host).map(lambda changed: Some(Done()) if changed else NOTHING), datetime.datetime.now(datetime.UTC), kept)

        return combined(self.held(identity, context), self._kept(identity)).bind(edited).map(lambda done: done.default_value(Unchanged(reason="No value changed")))

    def _reset(self, call: Call[Empty]) -> Outcome[Answer]:
        """Return every property to its default."""
        return self._recorded(call.identity, call.context, lambda attached, host: Ok(reset_group(attached.struct(host))))

    def _copy(self, call: Call[Empty]) -> Outcome[Answer]:
        """Copy the values to the clipboard."""
        values = self.held(call.identity, call.context).bind(lambda held: Snapshot.capture(held[0].struct(held[1])))
        return combined(values, context_member(call.context, bpy.types.WindowManager)).map(lambda snapshot, manager: snapshot.copied(manager)).map(lambda _: Done())

    def _paste(self, call: Call[Empty]) -> Outcome[Answer]:
        """Paste values from the clipboard."""

        def pasted(attached: Attached[bpy.types.PropertyGroup], host: PropertyOwner) -> Outcome[bool]:
            owners: Outcome[tuple[PropertyOwner, ...]] = Ok((host,)) if self.scope is None else self.scope.owners(call.context)
            return (
                combined(owners, context_member(call.context, bpy.types.WindowManager))
                .bind(lambda hosts, manager: Snapshot.pasted(manager, tuple(map(attached.struct, hosts))))
                .map(lambda outcomes: any(outcome.written for outcome in outcomes))
            )

        return self._recorded(call.identity, call.context, pasted)

    def _restore(self, call: Call[StepForm]) -> Outcome[Answer]:
        """Restore earlier or later values."""

        def stepped(held: tuple[Attached[bpy.types.PropertyGroup], PropertyOwner], kept: Retention) -> Outcome[Option[None]]:
            return held[0].stepped(held[1], call.properties.offset, datetime.datetime.now(datetime.UTC), kept)

        return combined(self.held(call.identity, call.context), self._kept(call.identity)).bind(stepped).map(_moved)

    def _forget(self, call: Call[StepForm]) -> Outcome[Answer]:
        """Remove values from the history."""
        return self.held(call.identity, call.context).bind(lambda held: held[0].forgotten(held[1], call.properties.offset)).map(_moved)

    def _lock(self, call: Call[FieldForm]) -> Outcome[Answer]:
        """Keep the property when presets apply."""
        return self.held(call.identity, call.context).bind(lambda held: held[0].toggled(held[1], call.properties.field)).map(lambda _: Done())


@dataclass(frozen=True)
class _FormHeader:
    form: Form

    @property
    def _buttons(self) -> tuple[Button, Button]:
        return Button(self.form.values, text="", icon="PRESET"), Button(self.form.commands.reset, text="")

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        return acquired_rows(self._buttons)

    def drawn(self, identity: Identity, /) -> Outcome[Draw[BpyStruct]]:
        def shown(read: HostReader, draw: Draw[BpyStruct], layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, held: Identity) -> None:
            for host in read(context, data).to_list():
                line = layout.row(align=True)
                line.emboss = "NONE"
                line.context_pointer_set(self.form.pointer, host)
                draw(line, context, data, held)

        return combined(self.form.host_reader(identity), drawing(identity, self._buttons)).map(partial(partial, shown))


@dataclass(frozen=True)
class _FormValues:
    form: Form

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        return acquired_rows((*self.form.commands, self.form.preset_list))

    def drawn(self, identity: Identity, /) -> Outcome[Draw[BpyStruct]]:
        form, commands = self.form, self.form.commands
        presets = () if form.preset_list is None else (form.preset_list, self._locks)
        clipboard = Layout.row(Button(commands.copy), Button(commands.paste), align=True)
        return drawing(identity, (*presets, separator(), clipboard, Layout.row(*step_buttons(commands.restore, 1), align=True), self._history))

    def _locks(self, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, identity: Identity) -> None:
        for attached, host in identity.telemetry.settled(self.form.held(identity, context)).to_list():
            locks, declared = identity.telemetry.settled(attached.locks(host)).default_value(frozenset()), annotated(attached.form)
            for prop in rna_definition(attached.struct(host)).properties:
                if (name := prop.identifier) in declared:
                    icon = "LOCKED" if name in locks else "UNLOCKED"
                    Button(Placement(self.form.commands.lock, {"field": name}), text=prop.name, text_ctxt=prop.translation_context, icon=icon).draw(layout, context, identity)

    def _history(self, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, identity: Identity) -> None:
        commands = self.form.commands
        for history in identity.telemetry.settled(self.form.held(identity, context).bind(lambda held: held[0].history(held[1]))).to_list():
            for offset, entry in (*enumerate(history.past, 1), *((-index, entry) for index, entry in enumerate(history.future, 1))):
                line = layout.row(align=True)
                text = f"{entry.moment.astimezone():%X}"
                Button(Placement(commands.restore, {"offset": offset}), text=text, translate=False, icon="BACK" if offset > 0 else "FORWARD").draw(line, context, identity)
                Button(Placement(commands.forget, {"offset": offset}), text="").draw(line, context, identity)


# --- [OPERATIONS] -----------------------------------------------------------------------


def fields(struct: type[BpyStruct], key: Identifier, controls: Mapping[str, Callable[[DataPath], Content]] = MappingProxyType({}), /) -> tuple[Content, ...]:
    """Returns a control per visible property a class declares, nested groups as panels and collections as lists over a panel of the selected item."""

    def field(name: str, definition: bpy.props._PropertyDeferred) -> tuple[Content, ...]:
        path, nested, target = DataPath(struct, name), f"{key}_{name}", definition.keywords.get("type")
        title, translation = str(definition.keywords.get("name", name)), str(definition.keywords.get("translation_context", DEFAULT_CONTEXT))
        folded = partial(Panel, title=title, translation_context=translation, default_closed=True)
        match definition.function:
            case _ if name in controls:
                return (controls[name](path),)
            case bpy.props.PointerProperty if isinstance(target, type) and issubclass(target, bpy.types.PropertyGroup):
                return (folded(key=nested, data=path, items=fields(target, nested, controls)),)
            case bpy.props.CollectionProperty if isinstance(target, type) and issubclass(target, bpy.types.PropertyGroup):
                listed, item = UIList(key=nested, collection=path), f"{nested}_item"
                return (listed, folded(key=item, data=listed, items=fields(target, item, controls)))
            case _:
                return (Property(path),)

    return tuple(item for name, definition in annotated(struct).items() if "HIDDEN" not in definition.keywords.get("options", ()) for item in field(name, definition))


def reset_group(group: bpy.types.PropertyGroup, /) -> bool:
    """Returns each stored member to its default and runs its update, nested groups member by member, answering whether any was stored."""
    inherited = bpy.types.PropertyGroup.bl_rna.properties

    def reset(prop: bpy.types.Property) -> bool:
        name = prop.identifier
        if isinstance(nested := getattr(group, name), bpy.types.PropertyGroup):
            return reset_group(nested)
        if group.is_property_readonly(name) or not group.is_property_set(name):
            return False
        if isinstance(prop, bpy.types.PointerProperty):
            setattr(group, name, None)
        group.property_unset(name)
        if not isinstance(prop, bpy.types.PointerProperty) and isinstance(member := resolve_path(group, (name,)), bpy.types.bpy_prop):
            member.update()
        return True

    changed = tuple(reset(prop) for prop in rna_definition(group).properties if prop.identifier not in inherited)
    return any(changed)


def custom_properties(kind: type[bpy.types.ID], /) -> Panel:
    """Returns a panel of the custom properties on data-blocks of a type, with Blender's buttons to add and edit them."""

    def shown(layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, _identity: Identity) -> None:
        block = Some(data) if isinstance(data, kind) else context_member(context, kind).to_option()
        seq.iter(lambda path: rna_prop_ui.draw(layout, context, path, kind))(block.bind(path_from_context).to_list())

    return Panel(key=f"{kind.__name__.lower()}_custom_properties", title=rna_prop_ui.PropertyPanel.bl_label, items=(shown,), default_closed=True)


def _moved(change: Option[object], /) -> Answer:
    return Done() if change.is_some() else Unchanged(reason="No history entry at offset")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Form", "custom_properties"]
