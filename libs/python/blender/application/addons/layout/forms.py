"""Draw and edit the settings an extension keeps on Blender's data."""

from collections.abc import Callable, Mapping
from dataclasses import dataclass
import datetime
from functools import cached_property, partial
from types import MappingProxyType
from typing import Annotated, Unpack

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec
import rna_prop_ui

from rasm.addons.addon import Addon
from rasm.addons.icons import Icon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Content, drawing, Layout, separator
from rasm.addons.layout.presets import PresetList, settings_command, step_buttons, StepForm
from rasm.addons.layout.properties import DataPath, NativeOptions, OwnerLookup, Property
from rasm.addons.lists import UIList
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Draw, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.panels import DEFAULT_CONTEXT, Panel
from rasm.addons.registration.declarations import Declaration, Declarations, declared_by
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.addons.settings.definitions import group_target, property_definitions
from rasm.addons.settings.presets import Preset
from rasm.datablocks.ids.scopes import Scoped
from rasm.datablocks.rna.structs import BpyStruct, context_member, path_from_context, property_at, rna_definition
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import PropertyOwner
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.history import Retention

# --- [TYPES] ----------------------------------------------------------------------------

type HostReader = Callable[[bpy.types.Context, BpyStruct], Option[PropertyOwner]]


class PropertyOptions(NativeOptions, total=False):
    """Options `properties` gives every row."""

    icon: Icon
    scope: Scoped
    text: str
    text_ctxt: str
    translate: bool


class FieldForm(bpy.types.PropertyGroup):
    """Property a lock button names."""

    field: Annotated[str, bpy.props.StringProperty(name="Property", description="Property to lock or unlock", options={"HIDDEN"})]


@dataclass(frozen=True, slots=True, kw_only=True)
class _FormCommands:
    reset: Operator
    copy: Operator
    paste: Operator
    restore: Operator[StepForm]
    forget: Operator[StepForm]
    lock: Operator[FieldForm]


class Form(msgspec.Struct, frozen=True, dict=True):
    """Every property of an attached form, nested groups as panels and collections as lists, with reset, history, clipboard and presets.

    The panel listing the form shows a reset button and a popover of the stored values in its header.
    `host` finds the data holding the form where neither the drawn data nor the context does. `scope` names the owners a paste reaches, and `controls` replaces the control of a property.
    """

    attachment: Attachment[bpy.types.PropertyGroup]
    host: DataPath | None = None
    presets: Preset[Snapshot] | None = None
    retention: Callable[[Addon], Outcome[Retention]] | None = None
    scope: Scoped[PropertyOwner] | None = None
    controls: Mapping[str, Callable[[DataPath], Content]] = MappingProxyType({})

    @property
    def values(self) -> Panel:
        """Popover of the presets, locks, clipboard and history."""
        commands, presets = self.commands, self.preset_list
        return Panel(
            key=f"{self.attachment.key}_values",
            title="Values",
            description="Copy values and restore earlier values" if presets is None else "Apply presets, lock properties, copy values, and restore earlier values",
            items=(
                *(() if presets is None else (presets, Layout(self._draw_locks, prerequisites=(commands.lock,)))),
                separator(),
                Layout.row(Button(commands.copy), Button(commands.paste), align=True),
                Layout.row(*step_buttons(commands.restore, 1), align=True),
                Layout(self._draw_history, prerequisites=(commands.restore, commands.forget)),
            ),
        )

    @property
    def panel_header(self) -> Layout:
        """Buttons a panel listing the form draws in its header, none where no data holds the form."""
        buttons = Layout.row(Button(self.values, text="", icon="PRESET"), Button(self.commands.reset, text=""), align=True, emboss="NONE")

        def shown(read: HostReader, draw: Draw[BpyStruct], layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon) -> None:
            for host in read(context, data).to_list():
                line = layout.row(align=True)
                line.context_pointer_set(self.pointer, host)
                draw(line, context, data, addon)

        def built(addon: Addon) -> Outcome[tuple[Content, ...]]:
            return self.host_reader(addon).map(lambda read: (partial(shown, read, drawing(addon, (buttons,))),))

        return Layout(build=built, prerequisites=(*self.prerequisites, buttons))

    @cached_property
    def preset_list(self) -> PresetList[Snapshot] | None:
        """Presets of the form, their locks and skipped properties left alone."""

        def current(addon: Addon, context: bpy.types.Context) -> Outcome[Snapshot]:
            return self.held(addon, context).bind(lambda held: held[0].preset(held[1]))

        def matching(addon: Addon, context: bpy.types.Context, values: tuple[Snapshot, ...]) -> Outcome[tuple[bool, ...]]:
            def checked(attached: Attached[bpy.types.PropertyGroup], host: PropertyOwner) -> Outcome[tuple[bool, ...]]:
                group = attached.struct(host)
                return attached.excluded(host, incoming=values).bind(lambda kept: accumulated(value.matches(group, kept) for value in values))

            return self.held(addon, context).bind(lambda held: checked(*held))

        def applied(addon: Addon, context: bpy.types.Context, value: Snapshot) -> Outcome[OperatorResult]:
            return self._recorded(addon, context, lambda attached, host: attached.applied(host, value))

        return None if self.presets is None else PresetList(preset=self.presets, current=current, apply=applied, matches=matching)

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attached form, and the one the host is found through."""
        return (self.attachment, *(self.host.prerequisites if self.host is not None else ()))

    def declarations(self, addon: Addon, /) -> Outcome[Declarations]:
        """Acquires what the controls reach."""
        return self.attachment.bound(addon).map(lambda attached: declared_by(properties(attached.form, controls=self.controls)))

    # --- [DRAWING]

    def drawn(self, addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Resolves the form, its holder and its controls once."""

        def realized(attached: Attached[bpy.types.PropertyGroup], read: HostReader) -> Draw[BpyStruct]:
            draw = drawing(addon, properties(attached.form, controls=self.controls))
            return lambda layout, context, data, held: seq.iter(lambda host: draw(layout, context, attached.struct(host), held))(read(context, data).to_list())

        return combined(self.attachment.bound(addon), self.host_reader(addon)).map(realized)

    def _draw_locks(self, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
        for attached, host in addon.log.to_option(self.held(addon, context)).to_list():
            locks, declared = addon.log.to_option(attached.locks(host)).default_value(frozenset()), property_definitions(attached.form)
            for prop in rna_definition(attached.struct(host)).properties:
                if (name := prop.identifier) in declared:
                    icon = "LOCKED" if name in locks else "UNLOCKED"
                    Button(OperatorCall(self.commands.lock, {"field": name}), text=prop.name, text_ctxt=prop.translation_context, icon=icon).draw(layout, context, addon)

    def _draw_history(self, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
        for history in addon.log.to_option(self.held(addon, context).bind(lambda held: held[0].history(held[1]))).to_list():
            for offset, entry in (*enumerate(history.past, 1), *((-index, entry) for index, entry in enumerate(history.future, 1))):
                line = layout.row(align=True)
                text = f"{entry.moment.astimezone():%X}"
                Button(OperatorCall(self.commands.restore, {"offset": offset}), text=text, translate=False, icon="BACK" if offset > 0 else "FORWARD").draw(line, context, addon)
                Button(OperatorCall(self.commands.forget, {"offset": offset}), text="").draw(line, context, addon)

    def host_reader(self, addon: Addon, /) -> Outcome[HostReader]:
        """Returns the lookup of the data holding the form."""
        owner = self.attachment.owner

        def found(value: object) -> Option[PropertyOwner]:
            return Some(value) if isinstance(value, owner) else NOTHING

        if self.host is None:
            return Ok(lambda context, data: found(data).or_else_with(lambda: context_member(context, owner).to_option()))
        return self.host.resolved(addon).map(lambda path: lambda context, data: path.at(context, data).bind(lambda place: found(getattr(*place))))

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
            reset=settings_command(f"reset_{key}", None, self._reset, icon="LOOP_BACK", undo=True),
            copy=settings_command(f"copy_{key}", None, self._copy, icon="COPYDOWN"),
            paste=settings_command(f"paste_{key}", None, self._paste, icon="PASTEDOWN", undo=True),
            restore=settings_command(f"restore_{key}", StepForm, self._restore, icon="RECOVER_LAST", undo=True),
            forget=settings_command(f"forget_{key}", StepForm, self._forget, icon="X", undo=True),
            lock=settings_command(f"lock_{key}", FieldForm, self._lock, icon="LOCKED", undo=True),
        )

    def held(self, addon: Addon, context: bpy.types.Context, /) -> Outcome[tuple[Attached[bpy.types.PropertyGroup], PropertyOwner]]:
        """Returns the form with the data a button or popover acts on."""

        def located(read: HostReader) -> Outcome[PropertyOwner]:
            pointer = getattr(context, self.pointer, None)
            host = Some(pointer) if isinstance(pointer, self.attachment.owner) else read(context, context)
            return host.to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member=self.attachment.owner))

        return combined(self.attachment.bound(addon), self.host_reader(addon).bind(located)).outcome

    def _kept(self, addon: Addon, /) -> Outcome[Retention]:
        return Ok(Retention()) if self.retention is None else self.retention(addon)

    def _recorded(self, addon: Addon, context: bpy.types.Context, write: Callable[[Attached[bpy.types.PropertyGroup], PropertyOwner], Outcome[bool]], /) -> Outcome[OperatorResult]:
        """Runs an edit, keeping the values before it when it changes one."""

        def edited(held: tuple[Attached[bpy.types.PropertyGroup], PropertyOwner], kept: Retention) -> Outcome[Option[Finished]]:
            attached, host = held
            return attached.recorded(host, lambda: write(attached, host).map(lambda changed: Some(Finished()) if changed else NOTHING), datetime.datetime.now(datetime.UTC), kept)

        return combined(self.held(addon, context), self._kept(addon)).bind(edited).map(lambda done: done.default_value(Cancelled(reason="No value changed")))

    def _reset(self, call: Call) -> Outcome[OperatorResult]:
        """Return every property to its default."""
        return self._recorded(call.addon, call.context, lambda attached, host: Ok(reset_group(attached.struct(host))))

    def _copy(self, call: Call) -> Outcome[OperatorResult]:
        """Copy the values to the clipboard."""
        values = self.held(call.addon, call.context).bind(lambda held: Snapshot.capture(held[0].struct(held[1])))
        return combined(values, context_member(call.context, bpy.types.WindowManager)).map(lambda snapshot, manager: snapshot.copied(manager)).map(lambda _: Finished())

    def _paste(self, call: Call) -> Outcome[OperatorResult]:
        """Paste values from the clipboard."""

        def pasted(attached: Attached[bpy.types.PropertyGroup], host: PropertyOwner) -> Outcome[bool]:
            owners: Outcome[tuple[PropertyOwner, ...]] = Ok((host,)) if self.scope is None else self.scope.owners(call.context)
            return (
                combined(owners, context_member(call.context, bpy.types.WindowManager))
                .bind(lambda hosts, manager: Snapshot.pasted(manager, tuple(map(attached.struct, hosts))))
                .map(lambda outcomes: any(outcome.written for outcome in outcomes))
            )

        return self._recorded(call.addon, call.context, pasted)

    def _restore(self, call: Call[StepForm]) -> Outcome[OperatorResult]:
        """Restore earlier or later values."""

        def stepped(held: tuple[Attached[bpy.types.PropertyGroup], PropertyOwner], kept: Retention) -> Outcome[Option[None]]:
            return held[0].stepped(held[1], call.properties.offset, datetime.datetime.now(datetime.UTC), kept)

        return combined(self.held(call.addon, call.context), self._kept(call.addon)).bind(stepped).map(_moved)

    def _forget(self, call: Call[StepForm]) -> Outcome[OperatorResult]:
        """Remove values from the history."""
        return self.held(call.addon, call.context).bind(lambda held: held[0].forgotten(held[1], call.properties.offset)).map(_moved)

    def _lock(self, call: Call[FieldForm]) -> Outcome[OperatorResult]:
        """Keep the property when presets apply."""
        return self.held(call.addon, call.context).bind(lambda held: held[0].toggled(held[1], call.properties.field)).map(lambda _: Finished())


# --- [OPERATIONS] -----------------------------------------------------------------------


def properties(
    root: type[BpyStruct] | Attachment[bpy.types.PropertyGroup],
    /,
    *names: str,
    owner: OwnerLookup | None = None,
    controls: Mapping[str, Callable[[DataPath], Content]] = MappingProxyType({}),
    **options: Unpack[PropertyOptions],
) -> tuple[Content, ...]:
    """Returns the control of each named property, of every visible one a form declares while none is named.

    A nested group is a panel, and a collection a list over a panel of its selected item. `controls` replaces the control of a property, and `owner` finds the form where neither the drawn data nor the context is one.
    """
    form = root if isinstance(root, type) else root.form
    declared = property_definitions(form)

    def control(name: str) -> tuple[Content, ...]:
        path, definition = DataPath(root, name, owner=owner), declared.get(name)
        if name in controls:
            return (controls[name](path),)
        if definition is None or (target := group_target(definition)) is None:
            return (Property(path, **options),)
        nested, inner = f"{root.__name__.lower() if isinstance(root, type) else root.key}_{name}", properties(target, controls=controls)
        title, context = str(definition.keywords.get("name", name)), str(definition.keywords.get("translation_context", DEFAULT_CONTEXT))
        folded = partial(Panel, title=title, translation_context=context, items=inner, default_closed=True)
        if definition.function is bpy.props.PointerProperty:
            return (folded(key=nested, data=path),)
        listed = UIList(key=nested, collection=path)
        return listed, folded(key=f"{nested}_item", data=listed.selected)

    visible = (name for name, definition in declared.items() if "HIDDEN" not in definition.keywords.get("options", ()))
    return tuple(item for name in names or visible for item in control(name))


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
        if not isinstance(prop, bpy.types.PointerProperty) and isinstance(member := property_at(group, name), bpy.types.bpy_prop):
            member.update()
        return True

    changed = tuple(reset(prop) for prop in rna_definition(group).properties if prop.identifier not in inherited)
    return any(changed)


def custom_properties(kind: type[bpy.types.ID], /) -> Panel:
    """Returns a panel of the custom properties on data-blocks of a type, with Blender's buttons to add and edit them."""

    def shown(layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, _addon: Addon) -> None:
        block = Some(data) if isinstance(data, kind) else context_member(context, kind).to_option()
        seq.iter(lambda path: rna_prop_ui.draw(layout, context, path, kind))(block.bind(path_from_context).to_list())

    return Panel(key=f"{kind.__name__.lower()}_custom_properties", title=rna_prop_ui.PropertyPanel.bl_label, items=(shown,), default_closed=True)


def _moved(change: Option[object], /) -> OperatorResult:
    return Finished() if change.is_some() else Cancelled(reason="No history entry at offset")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Form", "custom_properties", "properties"]
