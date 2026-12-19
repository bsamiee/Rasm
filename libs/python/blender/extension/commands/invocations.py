"""Invoke forms over Blender 5.4 window manager popups, confirmations, file and folder browsers, and cursor picks."""

from collections.abc import Callable, Iterable
from functools import partial
from pathlib import Path
from types import MethodType
from typing import Annotated, ClassVar, Literal, Self, TYPE_CHECKING

import bpy
from bpy_extras.io_utils import ExportHelper, ImportHelper
from expression import Error, NOTHING, Ok, Option
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import Fault, Outcome, Reason

from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions
from ..data.rna.descriptors import written
from ..data.rna.paths import preferred, rna_definition, rooted
from ..data.rna.properties import annotated
from ..errors import HostReason
from .operators import Answer, Body, Call, Done

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------


class _Browsed(bpy.types.Operator):
    """Operator a file or folder browser fills, the accepted folder its `directory`."""

    directory: Annotated[str, bpy.props.StringProperty(subtype="DIR_PATH", options={"HIDDEN", "SKIP_SAVE"})]


class _Opening(_Browsed):
    """Import browser operator holding multi-file `files` beside `ImportHelper.filepath`."""

    filepath: str
    files: Annotated[Iterable[bpy.types.OperatorFileListElement], bpy.props.CollectionProperty(type=bpy.types.OperatorFileListElement, options={"HIDDEN", "SKIP_SAVE"})]


class _Saving(bpy.types.Operator):
    """Export browser operator holding the exact destinations approved in its popup."""

    filepath: str
    confirmed_paths: tuple[Path, ...] = ()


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

    def classed(self, body: Body[T], base: type[bpy.types.Operator], /) -> Acquisitions:
        """Binds the opener to the operator's form and native undo flags."""
        options = (base.bl_options - {"UNDO_GROUPED"}) | {"UNDO"} if self.undo else base.bl_options
        return (body.derived(base, {"invoke": body.invoking(lambda operator, context, event: self.opening(body.call(operator, context), operator, event)), "bl_options": options}),)


class Suppressible[T: bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Properties dialog over a computed message while add-on preferences' `ask_<key>` flag holds."""

    asks: ClassVar[bool] = True
    message: Callable[[bpy.types.Context, T], Outcome[str]]
    icon: "rna_enums.IconItems" = "NONE"
    dialog: Callable[[bpy.types.Operator], set["rna_enums.OperatorReturnItems"]] = bpy.types.WindowManager.invoke_props_dialog

    @staticmethod
    def flag(key: Key, /) -> str:
        """Returns the add-on preferences flag a command's confirmation reads."""
        return f"ask_{key}"

    def classed(self, body: Body[T], base: type[bpy.types.Operator], /) -> Acquisitions:
        """Derives the class asking while the flag holds or no flag is declared, running the body directly otherwise."""
        flag, form = self.flag(body.command.key), annotated(body.command.form)

        def declared() -> Option[bpy.types.AddonPreferences]:
            return body.identity.preferences(bpy.types.AddonPreferences).filter(lambda held: flag in rna_definition(held).properties)

        def answered(operator: _Suppressing, context: bpy.types.Context, answer: Answer) -> Answer:
            write = partial(preferred, package=body.identity.package, write=lambda held: written(held, (flag,), value=False))
            match answer:
                case Done() if operator.suppress and declared().is_some():
                    skipped = rooted(bpy.types.Preferences, context).bind(write).swap().default_value(())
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


class Open[T: bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Import file browser filtering by the formats the properties choose, supporting single and multi-file drag-and-drop."""

    asks: ClassVar[bool] = True
    extensions: Callable[[T], tuple[str, ...]]
    confirm_text: str = ""

    def classed(self, body: Body[T], base: type[bpy.types.Operator], /) -> Acquisitions:
        """Derives the `ImportHelper` class running the body over the chosen files."""

        def chosen(operator: _Opening, context: bpy.types.Context) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            return Ok(body.chose(operator, context, _selected_paths(operator.filepath, operator.directory, operator.files)))

        def opened(operator: _Opening, context: bpy.types.Context, _event: bpy.types.Event) -> Outcome[set[str]]:
            if not operator.properties.is_property_set("filepath") and (paths := _selected_paths("", operator.directory, operator.files)):
                operator.filepath = str(paths[0])
            show: Callable[[bpy.types.Context, str], set[str]] = MethodType(ImportHelper.invoke_popup, operator)
            return Ok(show(context, self.confirm_text))

        def check(operator: _Opening, context: bpy.types.Context) -> bool:
            return _checking(body, operator, context, native=MethodType(ImportHelper.check, operator)(context))

        return (body.derived(base, {"check": check, "execute": body.browsing(chosen), "invoke": body.invoking(opened)}, ImportHelper, _Opening, properties={"filter_glob": _globbed(self.extensions)}),)


class Folder(msgspec.Struct, frozen=True):
    """Folder browser running the body over the chosen directory."""

    asks: ClassVar[bool] = True

    @staticmethod
    def classed[T: bpy.types.PropertyGroup](body: Body[T], base: type[bpy.types.Operator], /) -> Acquisitions:
        """Derives the class filtering the browser to folders and running the body over the accepted directory."""

        def chosen(operator: _Browsed, context: bpy.types.Context) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            return Ok(body.chose(operator, context, _selected_paths(operator.directory)))

        def opened(operator: _Browsed, context: bpy.types.Context, _event: bpy.types.Event) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            return rooted(bpy.types.WindowManager, context).map(lambda manager: manager.fileselect_add(operator)).map(lambda _: {"RUNNING_MODAL"})

        return (
            body.derived(
                base, {"execute": body.browsing(chosen), "invoke": body.invoking(opened)}, _Browsed, properties={"filter_folder": bpy.props.BoolProperty(default=True, options={"HIDDEN", "SKIP_SAVE"})}
            ),
        )


class Save[T: bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Export file browser with optional output destinations, existing destinations confirmed once per invocation."""

    asks: ClassVar[bool] = True
    extensions: Callable[[T], tuple[str, *tuple[str, ...]]]
    destinations: Option[Callable[[Path, T], tuple[Path, ...]]] = NOTHING

    def classed(self, body: Body[T], base: type[bpy.types.Operator], /) -> Acquisitions:
        """Derives the `ExportHelper` class, confirming replacement of existing destinations before the body runs."""

        def located(operator: _Saving) -> tuple[Path, ...]:
            return tuple(found for path in _selected_paths(operator.filepath) for found in self.destinations.map(lambda project: project(path, body.properties(operator))).default_value((path,)))

        def replaced(operator: _Saving, paths: tuple[Path, ...], found: tuple[Path, ...]) -> set["rna_enums.OperatorReturnItems"]:
            operator.confirmed_paths = paths
            iface = bpy.app.translations.pgettext_iface
            return bpy.types.WindowManager.invoke_confirm(operator, None, title=iface("Replace existing files?"), message="\n".join(map(str, found)), confirm_text=iface("Replace"), translate=False)

        def chosen(operator: _Saving, context: bpy.types.Context) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            match operator.confirmed_paths:
                case (first, *rest):
                    operator.confirmed_paths = ()
                    return Ok(body.chose(operator, context, (first, *rest)))
                case _:
                    paths = located(operator)
                    confirming = self.destinations.is_some() and operator.options.is_invoke and not operator.options.is_repeat
                    existing = _present(paths).map_error(partial(Fault.of, Reason.UNREADABLE, paths)) if confirming else Ok(())
                    return existing.bind(lambda found: _opening(operator, lambda: Ok(replaced(operator, paths, found))) if found else Ok(body.chose(operator, context, paths)))

        def extension(operator: bpy.types.Operator) -> str:
            return self.extensions(body.properties(operator))[0]

        def opened(operator: _Saving, context: bpy.types.Context, event: bpy.types.Event) -> Outcome[set[str]]:
            show: Callable[[bpy.types.Context, bpy.types.Event], set[str]] = MethodType(ExportHelper.invoke, operator)
            return Ok(show(context, event))

        def check(operator: _Saving, context: bpy.types.Context) -> bool:
            return _checking(body, operator, context, native=MethodType(ExportHelper.check, operator)(context))

        unchecked = {"check_existing": bpy.props.BoolProperty(default=False, options={"HIDDEN", "SKIP_SAVE"})} if self.destinations.is_some() else {}
        return (
            body.derived(
                base,
                {"filename_ext": property(extension), "check": check, "execute": body.browsing(chosen), "invoke": body.invoking(opened)},
                ExportHelper,
                _Saving,
                properties={"filter_glob": _globbed(self.extensions), **unchecked},
            ),
        )


class Pick(msgspec.Struct, frozen=True, kw_only=True):
    """Invocation the host defers until the pointer picks a location, showing the pending cursor."""

    asks: ClassVar[bool] = False
    cursor: "rna_enums.WindowCursorItems"

    def classed[T: bpy.types.PropertyGroup](self, body: Body[T], base: type[bpy.types.Operator], /) -> Acquisitions:
        """Derives the class declaring `DEPENDS_ON_CURSOR` with `bl_cursor_pending`."""
        return (body.derived(base, {"bl_options": base.bl_options | {"DEPENDS_ON_CURSOR"}, "bl_cursor_pending": self.cursor}),)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _checking[T: bpy.types.PropertyGroup](body: Body[T], operator: bpy.types.Operator, context: bpy.types.Context, /, *, native: bool) -> bool:
    """Class `check` running the file helper's check and the command's, redrawing when either changed a property."""
    declared = body.command.check.map(lambda callback: callback(operator, context)).default_value(value=False)
    return native or declared


def _selected_paths(filename: str, directory: str = "", files: Iterable[bpy.types.OperatorFileListElement] = (), /) -> tuple[Path, ...]:
    path = Path(bpy.path.abspath(filename)) if filename else None
    folder = Path(bpy.path.abspath(directory)) if directory else path.parent if path is not None else Path()
    return tuple(folder / item.name for item in files if item.name) or ((path,) if path is not None else ())


def _opening[R](operator: bpy.types.Operator, show: Callable[[], Outcome[R]], /) -> Outcome[R]:
    try:
        return show()
    except (RuntimeError, TypeError) as error:
        return Error(Fault.of(HostReason.REFUSED, operator.bl_idname, error))


def _globbed[T: bpy.types.PropertyGroup](extensions: Callable[[T], tuple[str, ...]], /) -> bpy.props._PropertyDeferred:
    """File browser `filter_glob` property over the extensions the properties choose."""

    def glob(properties: T) -> str:
        return ";".join(f"*{extension}" for extension in extensions(properties))

    return bpy.props.StringProperty(options={"HIDDEN", "SKIP_SAVE"}, get=glob)


@catch(exception=OSError)
def _present(paths: tuple[Path, ...], /) -> tuple[Path, ...]:
    """Returns the paths that exist, raising on stat refusal."""
    return tuple(path for path in paths if path.exists())
