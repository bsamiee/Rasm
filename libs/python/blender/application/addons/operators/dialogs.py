"""Dialogs, searches, confirmations and menus an operator opens before it runs, and the scope a person chooses in one."""

from collections.abc import Callable
from functools import partial
from typing import Annotated, Literal, Self, TYPE_CHECKING

import bpy
from expression import Ok, Option, option
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.operators.operator import Body, Call, Draw
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.addons.settings.definitions import property_definitions
from rasm.datablocks.ids.scopes import Scope
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import addon_preferences, context_member, rna_definition
from rasm.datablocks.rna.writes import write
from rasm.records.faults import combined, converted_value, Outcome
from rasm.records.fields import Identifier
from rasm.records.structs import Case

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [TYPES] ----------------------------------------------------------------------------


class _Suppressing(bpy.types.Operator):
    """Operator whose dialog ends in a box that keeps it from opening again."""

    suppress: Annotated[bool, bpy.props.BoolProperty(name="Do not show again", options={"SKIP_SAVE"})]


class Popup[T: bpy.types.PropertyGroup = bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Popup an operator opens before it runs.

    A dialog shows the message, then the operator's own `draw` or the named settings, every visible one while none is named.
    A suppressible one adds a box that turns it off in the extension's preferences, after which the operator runs at once.
    """

    opening: Callable[[Call[T], bpy.types.Operator, bpy.types.Event], Outcome[set["rna_enums.OperatorReturnItems"] | None]]
    message: str | Callable[[Call[T]], Outcome[str]] = ""
    fields: tuple[str, ...] | None = None
    icon: "rna_enums.IconItems" = "NONE"
    suppressible: bool = False
    undo: bool = False
    asks: bool = True

    # --- [FORMS]

    @classmethod
    def dialog(
        cls,
        show: Callable[[bpy.types.Operator], set["rna_enums.OperatorReturnItems"]] = bpy.types.WindowManager.invoke_props_dialog,
        /,
        *,
        message: str | Callable[[Call[T]], Outcome[str]] = "",
        fields: tuple[str, ...] | None = None,
        icon: "rna_enums.IconItems" = "NONE",
        suppressible: bool = False,
    ) -> Self:
        """Show the settings and run once they are confirmed. `show` is the window manager call with its width or button text bound."""
        return cls(opening=lambda _call, operator, _event: Ok(show(operator)), message=message, fields=fields, icon=icon, suppressible=suppressible)

    @classmethod
    def search(cls) -> Self:
        """Search the operator's primary enum and run on the chosen item."""
        return cls(opening=lambda _call, operator, _event: Ok(bpy.types.WindowManager.invoke_search_popup(operator)))

    @classmethod
    def display(cls, *, width: int = 300, auto_keymap: bool = False) -> Self:
        """Show the operator's layout without a button that runs it."""
        return cls(opening=lambda _call, operator, _event: Ok(bpy.types.WindowManager.invoke_popup(operator, width=width, auto_keymap=auto_keymap)))

    @classmethod
    def properties(cls) -> Self:
        """Run the operator again at each edit of its settings, as Blender's redo panel does."""
        return cls(opening=lambda _call, operator, event: Ok(bpy.types.WindowManager.invoke_props_popup(operator, event)), undo=True)

    @classmethod
    def confirm(
        cls,
        confirm_text: str = "",
        *,
        message: str | Callable[[Call[T]], Outcome[str]] = "",
        icon: Literal["NONE", "WARNING", "QUESTION", "ERROR", "INFO"] = "NONE",
        title: str = "",
        text_ctxt: str = "",
        translate: bool = True,
    ) -> Self:
        """Ask before the operator runs, with a message that may be read from the call."""

        def confirmed(call: Call[T], operator: bpy.types.Operator, event: bpy.types.Event) -> Outcome[set["rna_enums.OperatorReturnItems"] | None]:
            return stated(message, call).map(
                lambda text: bpy.types.WindowManager.invoke_confirm(operator, event, title=title, message=text, confirm_text=confirm_text, icon=icon, text_ctxt=text_ctxt, translate=translate)
            )

        return cls(opening=confirmed)

    @classmethod
    def layout[M: bpy.types.UIPieMenu | bpy.types.UIPopover | bpy.types.UIPopupMenu](
        cls, present: Callable[[bpy.types.Context, bpy.types.Event, Callable[[M, bpy.types.Context], None]], None], draw: Draw[T], /
    ) -> Self:
        """Open a popup menu, pie or popover drawn over the settings."""

        def opened(call: Call[T], _operator: bpy.types.Operator, event: bpy.types.Event) -> Outcome[None]:
            def drawn(menu: M, context: bpy.types.Context) -> None:
                if menu.layout is not None:
                    draw(menu.layout, context, call.properties, call.addon)

            present(call.context, event, drawn)
            return Ok(None)

        return cls(opening=opened)

    # --- [CLASSES]

    @staticmethod
    def flag(key: Identifier, /) -> str:
        """Return the preference that says whether the dialog of an operator still opens."""
        return f"ask_{key}"

    def classed[F: bpy.types.PropertyGroup](self, body: Body[F], base: type[bpy.types.Operator], /) -> Declarations:
        """Derive the operator class that opens the popup."""

        def draw(operator: bpy.types.Operator, context: bpy.types.Context) -> None:
            seq.iter(lambda layout: self._drawn(body, layout, operator, context))(option.of_optional(operator.layout).to_list())

        def opened(operator: bpy.types.Operator, context: bpy.types.Context, event: bpy.types.Event) -> Outcome[set["rna_enums.OperatorReturnItems"] | None]:
            return self.opening(self._call(body.addon, operator, context), operator, event)

        options = (base.bl_options - {"UNDO_GROUPED"}) | {"UNDO"} if self.undo else base.bl_options
        members = {"bl_options": options, **({"draw": draw} if self.message or self.fields is not None or self.suppressible else {})}
        if not self.suppressible:
            return (body.derived(base, {**members, "invoke": body.invoking(opened)}),)

        flag = self.flag(body.definition.key)

        def silenced(context: bpy.types.Context) -> Outcome[None]:
            def kept(preferences: bpy.types.Preferences, _written: object) -> None:
                preferences.is_dirty = True

            cleared = addon_preferences(context, body.addon.package, bpy.types.AddonPreferences).bind(lambda held: write(held, {flag: False}))
            return combined(context_member(context, bpy.types.Preferences), cleared).map(kept)

        def answered(operator: _Suppressing, context: bpy.types.Context, result: OperatorResult) -> OperatorResult:
            match result:
                case Finished() if operator.suppress and _declared(body.addon, flag).is_some():
                    return msgspec.structs.replace(result, skipped=(*result.skipped, *silenced(context).swap().default_value(())))
                case _:
                    return result

        def execute(operator: _Suppressing, context: bpy.types.Context) -> set["rna_enums.OperatorReturnItems"]:
            return body.finished(operator, body.performed(operator, context).map(partial(answered, operator, context)))

        def asked(operator: _Suppressing, context: bpy.types.Context, event: bpy.types.Event) -> Outcome[set["rna_enums.OperatorReturnItems"] | None]:
            asking = _declared(body.addon, flag).map(lambda held: bool(getattr(held, flag))).default_value(value=True)
            return opened(operator, context, event) if asking else Ok(execute(operator, context))

        return (body.derived(base, {**members, "execute": execute, "invoke": body.invoking(asked)}, _Suppressing),)

    @staticmethod
    def _call(addon: Addon, operator: bpy.types.Operator, context: bpy.types.Context, /) -> Call[T]:
        return Call(addon=addon, context=context, properties=Body[T].properties(operator), options=operator.options)

    def _drawn[F: bpy.types.PropertyGroup](self, body: Body[F], layout: bpy.types.UILayout, operator: bpy.types.Operator, context: bpy.types.Context, /) -> None:
        addon, properties = body.addon, body.properties(operator)
        layout.use_property_split = True
        text = addon.log.to_option(stated(self.message, self._call(addon, operator, context))).default_value("")
        seq.iter(lambda line: layout.label_multiline(text=line, icon=self.icon))(text.splitlines())
        if (draw := body.definition.draw) is not None:
            draw(layout, context, properties, addon)
        else:
            form = body.definition.form
            declared = property_definitions(form) if form is not None else {}
            shown = self.fields if self.fields is not None else (prop.identifier for prop in rna_definition(properties).properties if prop.identifier in declared and not prop.is_hidden)
            seq.iter(lambda name: layout.prop(properties, name))(shown)
        if self.suppressible and _declared(addon, self.flag(body.definition.key)).is_some():
            layout.prop(properties, "suppress")


class ScopeForm(bpy.types.PropertyGroup):
    """Form with a scope to choose, and the collection a collection scope names.

    A form deriving from it declares `scope: Annotated[str, ScopeForm.choice(Scenes)]` to open on another scope.
    """

    @staticmethod
    def choice(default: type[Scope]) -> bpy.props._PropertyDeferred:
        """Return the scope setting with its first choice."""
        return bpy.props.EnumProperty(name="Scope", description="Owners the operator reaches", items=enum_items(Scope), default=default.__struct_config__.tag)

    scope: Annotated[str, bpy.props.EnumProperty(name="Scope", description="Owners the operator reaches", items=enum_items(Scope))]
    collection: Annotated[str, bpy.props.StringProperty(name="Collection", description="Collection whose objects a collection scope reaches")]

    @staticmethod
    def chosen(form: "ScopeForm", /) -> Outcome[Scope]:
        """Return the chosen scope, refusing a choice that names none."""
        return converted_value(Scope, form, {Case.__struct_config__.tag_field: form.scope, "collection": form.collection})


# --- [OPERATIONS] -----------------------------------------------------------------------


def stated[T: bpy.types.PropertyGroup](message: str | Callable[[Call[T]], Outcome[str]], call: Call[T], /) -> Outcome[str]:
    """Return a message, read from the call where it is a function of it."""
    return Ok(message) if isinstance(message, str) else message(call)


def _declared(addon: Addon, flag: str, /) -> Option[bpy.types.AddonPreferences]:
    return addon.preferences(bpy.types.AddonPreferences).filter(lambda held: flag in rna_definition(held).properties)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Popup", "ScopeForm"]
