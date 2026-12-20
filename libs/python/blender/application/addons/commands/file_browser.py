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
from rasm.datablocks.errors import HostReason
from rasm.datablocks.rna.paths import rooted
from rasm.records.faults import Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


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

        def replaced(operator: _Saving, paths: tuple[Path, ...], found: tuple[Path, ...]) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            operator.confirmed_paths = paths
            iface = bpy.app.translations.pgettext_iface
            try:
                return Ok(
                    bpy.types.WindowManager.invoke_confirm(operator, None, title=iface("Replace existing files?"), message="\n".join(map(str, found)), confirm_text=iface("Replace"), translate=False)
                )
            except (RuntimeError, TypeError) as error:
                operator.confirmed_paths = ()
                return Error(Fault.of(HostReason.REFUSED, operator.bl_idname, error))

        def chosen(operator: _Saving, context: bpy.types.Context) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            approved, operator.confirmed_paths = operator.confirmed_paths, ()
            paths = approved or tuple(
                found for path in _selected_paths(operator.filepath) for found in self.destinations.map(lambda project: project(path, body.properties(operator))).default_value((path,))
            )
            if not approved and self.destinations.is_some() and operator.options.is_invoke and not operator.options.is_repeat:
                match _present(paths):
                    case Error(error):
                        return Error(Fault.of(Reason.UNREADABLE, paths, error))
                    case Ok(found):
                        if found:
                            return replaced(operator, paths, found)
            return Ok(body.chose(operator, context, paths))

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


def _checking[T: bpy.types.PropertyGroup](body: Body[T], operator: bpy.types.Operator, context: bpy.types.Context, /, *, native: bool) -> bool:
    """Class `check` running the file helper's check and the command's, redrawing when either changed a property."""
    declared = body.command.check.map(lambda callback: callback(operator, context)).default_value(value=False)
    return native or declared


def _selected_paths(filename: str, directory: str = "", files: Iterable[bpy.types.OperatorFileListElement] = (), /) -> tuple[Path, ...]:
    path = Path(bpy.path.abspath(filename)) if filename else None
    folder = Path(bpy.path.abspath(directory)) if directory else path.parent if path is not None else Path()
    return tuple(folder / item.name for item in files if item.name) or ((path,) if path is not None else ())


def _globbed[T: bpy.types.PropertyGroup](extensions: Callable[[T], tuple[str, ...]], /) -> bpy.props._PropertyDeferred:
    """File browser `filter_glob` property over the extensions the properties choose."""

    def glob(properties: T) -> str:
        return ";".join(f"*{extension}" for extension in extensions(properties))

    return bpy.props.StringProperty(options={"HIDDEN", "SKIP_SAVE"}, get=glob)


@catch(exception=OSError)
def _present(paths: tuple[Path, ...], /) -> tuple[Path, ...]:
    """Returns the paths that exist, raising on stat refusal."""
    return tuple(path for path in paths if path.exists())


__all__ = ["Folder", "Open", "Save"]
