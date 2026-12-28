"""Native dialogs, menus, and confirmation prompts for add-on commands."""

from collections.abc import Callable
from functools import partial
from typing import Annotated, ClassVar, Literal, Self, TYPE_CHECKING

import bpy
from expression import Ok, Option
from expression.collections import seq
import msgspec

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Body, Draw
from rasm.addons.commands.results import Answer, Done
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.datablocks.rna.definitions import annotated
from rasm.datablocks.rna.structs import addon_preferences, context_member, rna_definition
from rasm.datablocks.rna.writes import written
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class _Suppressing(bpy.types.Operator):
    """Confirmation operator whose checkbox clears the add-on preferences flag after a run."""

    suppress: Annotated[bool, bpy.props.BoolProperty(name="Do not show again", options={"SKIP_SAVE"})]


class Popup[T: bpy.types.PropertyGroup](msgspec.Struct, frozen=True):
    """Interactive opening of an operator using its call, native operator and event.

    The opener also supports popovers, menus and pies by drawing with the active context's window manager.
    """

    asks: ClassVar[bool] = True
    opening: Callable[[Call[T], bpy.types.Operator, bpy.types.Event], Outcome[set["rna_enums.OperatorReturnItems"] | None]]
    undo: bool = False

    @classmethod
    def dialog(cls, show: Callable[[bpy.types.Operator], set["rna_enums.OperatorReturnItems"]] = bpy.types.WindowManager.invoke_props_dialog, /) -> Self:
        """Shows operator properties for confirmation. Bind native presentation options to `show`."""
        return cls(lambda _call, operator, _event: Ok(show(operator)))

    @classmethod
    def search(cls) -> Self:
        """Searches the operator's primary enumerated property."""
        return cls(lambda _call, operator, _event: Ok(bpy.types.WindowManager.invoke_search_popup(operator)))

    @classmethod
    def display(cls, *, width: int = 300, auto_keymap: bool = False) -> Self:
        """Displays the operator layout with optional Blender accelerators."""
        return cls(lambda _call, operator, _event: Ok(bpy.types.WindowManager.invoke_popup(operator, width=width, auto_keymap=auto_keymap)))

    @classmethod
    def properties(cls) -> Self:
        """Applies operator property edits live with Blender's undo and redo integration."""
        return cls(lambda _call, operator, event: Ok(bpy.types.WindowManager.invoke_props_popup(operator, event)), undo=True)

    @classmethod
    def confirm(
        cls,
        confirm_text: str = "",
        *,
        message: str | Callable[[bpy.types.Context, T], Outcome[str]] = "",
        icon: Literal["NONE", "WARNING", "QUESTION", "ERROR", "INFO"] = "NONE",
        title: str = "",
        text_ctxt: str = "",
        translate: bool = True,
    ) -> Self:
        """Asks before execution and lets the caller compute the message from the context and properties."""

        def confirmed(call: Call[T], operator: bpy.types.Operator, event: bpy.types.Event) -> Outcome[set["rna_enums.OperatorReturnItems"] | None]:
            prompt = Ok(message) if isinstance(message, str) else message(call.context, call.properties)
            return prompt.map(
                lambda text: bpy.types.WindowManager.invoke_confirm(operator, event, title=title, message=text, confirm_text=confirm_text, icon=icon, text_ctxt=text_ctxt, translate=translate)
            )

        return cls(confirmed)

    @classmethod
    def layout[M: bpy.types.UIPieMenu | bpy.types.UIPopover | bpy.types.UIPopupMenu](
        cls, present: Callable[[bpy.types.Context, bpy.types.Event, Callable[[M, bpy.types.Context], None]], None], draw: Draw[T], /
    ) -> Self:
        """Opens a native menu, pie, or popover over the command form."""

        def opened(call: Call[T], _operator: bpy.types.Operator, event: bpy.types.Event) -> Outcome[None]:
            def drawn(menu: M, context: bpy.types.Context) -> None:
                if menu.layout is not None:
                    draw(menu.layout, context, call.properties, call.identity)

            present(call.context, event, drawn)
            return Ok(None)

        return cls(opened)

    def classed(self, body: Body[T], base: type[bpy.types.Operator], /) -> Acquisitions:
        """Bind the popup and its undo behavior to the operator."""
        options = (base.bl_options - {"UNDO_GROUPED"}) | {"UNDO"} if self.undo else base.bl_options
        return (body.derived(base, {"invoke": body.invoking(lambda operator, context, event: self.opening(body.call(operator, context), operator, event)), "bl_options": options}),)


class Suppressible[T: bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Properties dialog over a computed message while add-on preferences' `ask_<key>` flag holds."""

    asks: ClassVar[bool] = True
    message: Callable[[bpy.types.Context, T], Outcome[str]]
    icon: "rna_enums.IconItems" = "NONE"
    dialog: Callable[[bpy.types.Operator], set["rna_enums.OperatorReturnItems"]] = bpy.types.WindowManager.invoke_props_dialog

    @staticmethod
    def flag(key: Identifier, /) -> str:
        """Name the preference that controls confirmation for this command."""
        return f"ask_{key}"

    def classed(self, body: Body[T], base: type[bpy.types.Operator], /) -> Acquisitions:
        """Derives the class asking while the flag holds or no flag is declared, running the body directly otherwise."""
        flag, form = self.flag(body.command.key), annotated(body.command.form)

        def declared() -> Option[bpy.types.AddonPreferences]:
            return body.identity.preferences(bpy.types.AddonPreferences).filter(lambda held: flag in rna_definition(held).properties)

        def answered(operator: _Suppressing, context: bpy.types.Context, answer: Answer) -> Answer:
            def write(preferences: bpy.types.Preferences) -> Outcome[None]:
                def dirty(_: object) -> None:
                    preferences.is_dirty = True

                return addon_preferences(context, body.identity.package, bpy.types.AddonPreferences).bind(lambda held: written(held, (flag,), value=False)).map(dirty)

            match answer:
                case Done() if operator.suppress and declared().is_some():
                    skipped = context_member(context, bpy.types.Preferences).bind(write).swap().default_value(())
                    return msgspec.structs.replace(answer, skipped=(*answer.skipped, *skipped))
                case _:
                    return answer

        def execute(operator: _Suppressing, context: bpy.types.Context) -> set["rna_enums.OperatorReturnItems"]:
            return body.finished(operator, body.performed(operator, context).map(partial(answered, operator, context)))

        def listed(layout: bpy.types.UILayout, _context: bpy.types.Context, properties: T, _identity: object) -> None:
            seq.iter(lambda name: layout.prop(properties, name))(prop.identifier for prop in rna_definition(properties).properties if prop.identifier in form and not prop.is_hidden)

        def drawn(layout: bpy.types.UILayout, context: bpy.types.Context, properties: T, identity: Identity) -> None:
            layout.use_property_split = True
            seq.iter(lambda text: layout.label_multiline(text=text, icon=self.icon))(identity.telemetry.settled(self.message(context, properties)).to_list())
            body.command.draw.default_value(listed)(layout, context, properties, identity)
            seq.iter(lambda _: layout.prop(properties, "suppress"))(declared().to_list())

        def asked(operator: _Suppressing, context: bpy.types.Context, _event: bpy.types.Event) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            asking = declared().map(lambda held: bool(getattr(held, flag))).default_value(value=True)
            return Ok(self.dialog(operator) if asking else execute(operator, context))

        return (body.derived(base, {"draw": body.drawing(drawn), "execute": execute, "invoke": body.invoking(asked)}, _Suppressing),)


# --- [OPERATIONS] -----------------------------------------------------------------------


def confirmed[S, T: bpy.types.PropertyGroup](
    binding: Callable[[Identity], Outcome[S]],
    message: Callable[[S, bpy.types.Context, T], Outcome[tuple[str, ...]]],
    fields: tuple[str, ...],
    layout: bpy.types.UILayout,
    context: bpy.types.Context,
    properties: T,
    identity: Identity,
    /,
) -> None:
    """Draws a confirmation dialog's message lines over what the identity binds, logging their faults, then the form fields it names."""
    seq.iter(lambda line: layout.label(text=line, translate=False))(identity.telemetry.settled(binding(identity).bind(lambda bound: message(bound, context, properties))).default_value(()))
    seq.iter(lambda name: layout.prop(properties, name))(fields)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Popup", "Suppressible", "confirmed"]
