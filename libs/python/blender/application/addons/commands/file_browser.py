"""Native file imports, exports, and folder selection for add-on commands."""

from collections.abc import Callable, Iterable
from pathlib import Path
from types import MethodType
from typing import Annotated, ClassVar, TYPE_CHECKING

import bpy
from bpy_extras.io_utils import ExportHelper, ImportHelper
from expression import Error, NOTHING, Ok, Option
from expression.extra.result import catch
import msgspec

from rasm.addons.commands.operators import Body
from rasm.addons.registration.declarations import Acquisitions
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.structs import context_member
from rasm.records.faults import Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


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


class Open[T: bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Import file browser filtering by the formats the properties choose, supporting single and multi-file drag-and-drop."""

    asks: ClassVar[bool] = True
    extensions: Callable[[T], tuple[str, ...]]
    confirm_text: str = ""

    def classed(self, body: Body[T], base: type[bpy.types.Operator], /) -> Acquisitions:
        """Bind file selection and drag and drop to the import command."""

        def chosen(operator: _Opening, context: bpy.types.Context) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            return Ok(body.chose(operator, context, _selected_paths(operator.filepath, operator.directory, operator.files)))

        def opened(operator: _Opening, context: bpy.types.Context, _event: bpy.types.Event) -> Outcome[set[str]]:
            if not operator.properties.is_property_set("filepath") and (paths := _selected_paths("", operator.directory, operator.files)):
                operator.filepath = str(paths[0])
            show: Callable[[bpy.types.Context, str], set[str]] = MethodType(ImportHelper.invoke_popup, operator)
            return Ok(show(context, self.confirm_text))

        return (_browser(body, base, _Opening, chosen, opened, native=ImportHelper, properties={"filter_glob": _globbed(self.extensions)}),)


class Folder(msgspec.Struct, frozen=True):
    """Folder browser running the body over the chosen directory."""

    asks: ClassVar[bool] = True

    @staticmethod
    def classed[T: bpy.types.PropertyGroup](body: Body[T], base: type[bpy.types.Operator], /) -> Acquisitions:
        """Derives the class filtering the browser to folders and running the body over the accepted directory."""

        def chosen(operator: _Browsed, context: bpy.types.Context) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            return Ok(body.chose(operator, context, _selected_paths(operator.directory)))

        def opened(operator: _Browsed, context: bpy.types.Context, _event: bpy.types.Event) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            return context_member(context, bpy.types.WindowManager).map(lambda manager: manager.fileselect_add(operator)).map(lambda _: {"RUNNING_MODAL"})

        return (_browser(body, base, _Browsed, chosen, opened, properties={"filter_folder": bpy.props.BoolProperty(default=True, options={"HIDDEN", "SKIP_SAVE"})}),)


class Save[T: bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Export file browser with optional output destinations, existing destinations confirmed once per invocation."""

    asks: ClassVar[bool] = True
    extensions: Callable[[T], tuple[str, *tuple[str, ...]]]
    destinations: Option[Callable[[Path, T], tuple[Path, ...]]] = NOTHING

    def classed(self, body: Body[T], base: type[bpy.types.Operator], /) -> Acquisitions:
        """Derives the `ExportHelper` class, confirming replacement of existing destinations before the body runs."""

        def replaced(operator: _Saving, paths: tuple[Path, ...], found: tuple[Path, ...]) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            operator.confirmed_paths = paths
            iface = bpy.app.translations.pgettext_iface
            try:
                return Ok(
                    bpy.types.WindowManager.invoke_confirm(operator, None, title=iface("Replace existing files?"), message="\n".join(map(str, found)), confirm_text=iface("Replace"), translate=False)
                )
            except (RuntimeError, TypeError) as error:
                operator.confirmed_paths = ()
                return Error(Fault.of(BlenderReason.REFUSED, operator.bl_idname, error))

        def chosen(operator: _Saving, context: bpy.types.Context) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            approved, operator.confirmed_paths = operator.confirmed_paths, ()
            paths = approved or tuple(
                found for path in _selected_paths(operator.filepath) for found in self.destinations.map(lambda project: project(path, body.properties(operator))).default_value((path,))
            )

            def execute() -> Outcome[set["rna_enums.OperatorReturnItems"]]:
                return Ok(body.chose(operator, context, paths))

            if not approved and self.destinations.is_some() and operator.options.is_invoke and not operator.options.is_repeat:
                return _present(paths).map_error(lambda error: Fault.of(Reason.UNREADABLE, paths, error)).bind(lambda found: replaced(operator, paths, found) if found else execute())
            return execute()

        def extension(operator: bpy.types.Operator) -> str:
            return self.extensions(body.properties(operator))[0]

        def opened(operator: _Saving, context: bpy.types.Context, event: bpy.types.Event) -> Outcome[set[str]]:
            show: Callable[[bpy.types.Context, bpy.types.Event], set[str]] = MethodType(ExportHelper.invoke, operator)
            return Ok(show(context, event))

        unchecked = {"check_existing": bpy.props.BoolProperty(default=False, options={"HIDDEN", "SKIP_SAVE"})} if self.destinations.is_some() else {}
        return (_browser(body, base, _Saving, chosen, opened, native=ExportHelper, members={"filename_ext": property(extension)}, properties={"filter_glob": _globbed(self.extensions), **unchecked}),)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _browser[T: bpy.types.PropertyGroup, O: bpy.types.Operator](
    body: Body[T],
    base: type[bpy.types.Operator],
    helper: type[O],
    choose: Callable[[O, bpy.types.Context], Outcome[set["rna_enums.OperatorReturnItems"]]],
    open_browser: Callable[[O, bpy.types.Context, bpy.types.Event], Outcome[Iterable[str] | None]],
    /,
    *,
    properties: dict[str, bpy.props._PropertyDeferred],
    members: dict[str, object] | None = None,
    native: type[ImportHelper | ExportHelper] | None = None,
) -> type[bpy.types.Operator]:
    def checked(operator: O, context: bpy.types.Context) -> bool:
        browser = native is not None and bool(MethodType(native.check, operator)(context))
        return browser | body.command.check.map(lambda callback: callback(operator, context)).default_value(value=False)

    callbacks = {"check": checked} if native is not None else {}
    mixins = (native, helper) if native is not None else (helper,)
    return body.derived(base, {**(members or {}), **callbacks, "execute": body.browsing(choose), "invoke": body.invoking(open_browser)}, *mixins, properties=properties)


def _selected_paths(filename: str, directory: str = "", files: Iterable[bpy.types.OperatorFileListElement] = (), /) -> tuple[Path, ...]:
    path = Path(bpy.path.abspath(filename)) if filename else None
    folder = Path(bpy.path.abspath(directory)) if directory else (path or Path()).parent
    return tuple(folder / item.name for item in files if item.name) or ((path,) if path is not None else ())


def _globbed[T: bpy.types.PropertyGroup](extensions: Callable[[T], tuple[str, ...]], /) -> bpy.props._PropertyDeferred:
    """File browser `filter_glob` property over the extensions the properties choose."""

    def glob(properties: T) -> str:
        return ";".join(f"*{extension}" for extension in extensions(properties))

    return bpy.props.StringProperty(options={"HIDDEN", "SKIP_SAVE"}, get=glob)


@catch(exception=OSError)
def _present(paths: tuple[Path, ...], /) -> tuple[Path, ...]:
    """Returns the paths that exist, raising on stat refusal."""
    return tuple(path for path in paths if path.exists(follow_symlinks=False))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Folder", "Open", "Save"]
