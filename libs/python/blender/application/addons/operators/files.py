"""Files an operator reads or writes, chosen in a file browser, dropped on Blender or exported from a collection."""

from collections.abc import Callable, Generator, Iterable
from contextlib import contextmanager, nullcontext
from functools import partial
from pathlib import Path
from types import MethodType
from typing import Annotated, Final, TYPE_CHECKING, TypeIs

import bpy
from bpy_extras.io_utils import ExportHelper, ImportHelper, poll_file_object_drop
from expression import Error, Ok
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.operator import Body, Flags, OperatorType
from rasm.addons.registration.classes import Interface, native_class
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.structs import context_member
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import label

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


class OpenFiles[T: bpy.types.PropertyGroup = bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Browser for one or more files to read, showing files of these suffixes, stated or read from the settings. Files dropped on Blender are confirmed without it."""

    extensions: tuple[str, ...] | Callable[[T], tuple[str, ...]]
    confirm_text: str = ""
    asks: bool = True

    def classed(self, body: Body[T], base: type[bpy.types.Operator], /) -> Declarations:
        """Derive the operator class over `ImportHelper`, taking chosen and dropped files."""

        def opened(operator: _Opening, context: bpy.types.Context, _event: bpy.types.Event) -> Outcome[Flags]:
            if not operator.properties.is_property_set("filepath") and (paths := _selected_paths("", operator.directory, operator.files)):
                operator.filepath = str(paths[0])
            show: Callable[[bpy.types.Context, str], Flags] = MethodType(ImportHelper.invoke_popup, operator)
            return Ok(show(context, self.confirm_text))

        def chosen(operator: _Opening) -> tuple[Path, ...]:
            return _selected_paths(operator.filepath, operator.directory, operator.files)

        return (_browser(body, base, _Opening, chosen, opened, native=ImportHelper, properties={"filter_glob": _globbed(self.extensions)}),)


class OpenFolder(msgspec.Struct, frozen=True, kw_only=True):
    """Browser for one folder."""

    asks: bool = True

    @staticmethod
    def classed[T: bpy.types.PropertyGroup](body: Body[T], base: type[bpy.types.Operator], /) -> Declarations:
        """Derive the operator class whose browser lists folders alone."""

        def opened(operator: _Browsed, context: bpy.types.Context, _event: bpy.types.Event) -> Outcome[Flags]:
            return context_member(context, bpy.types.WindowManager).map(lambda manager: manager.fileselect_add(operator)).map(lambda _: {"RUNNING_MODAL"})

        folders = {"filter_folder": bpy.props.BoolProperty(default=True, options={"HIDDEN", "SKIP_SAVE"})}
        return (_browser(body, base, _Browsed, lambda operator: _selected_paths(operator.directory), opened, properties=folders),)


class SaveFile[T: bpy.types.PropertyGroup = bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Browser for a file to write, which takes the first of its suffixes, stated or read from the settings.

    `destinations` names every file one choice writes. Blender then asks once before any of them is replaced.
    """

    extensions: tuple[str, *tuple[str, ...]] | Callable[[T], tuple[str, *tuple[str, ...]]]
    destinations: Callable[[Path, T], tuple[Path, ...]] | None = None
    asks: bool = True

    def classed(self, body: Body[T], base: type[bpy.types.Operator], /) -> Declarations:
        """Derive the operator class over `ExportHelper`."""
        destinations = self.destinations

        def written(operator: _Saving) -> tuple[Path, ...]:
            approved, operator.confirmed_paths = operator.confirmed_paths, ()
            paths = _selected_paths(operator.filepath)
            return approved or (paths if destinations is None else tuple(found for path in paths for found in destinations(path, body.properties(operator))))

        def replaced(operator: _Saving, paths: tuple[Path, ...], found: tuple[Path, ...]) -> Outcome[Flags]:
            operator.confirmed_paths = paths
            iface = bpy.app.translations.pgettext_iface
            try:
                return Ok(
                    bpy.types.WindowManager.invoke_confirm(operator, None, title=iface("Replace existing files?"), message="\n".join(map(str, found)), confirm_text=iface("Replace"), translate=False)
                )
            except (RuntimeError, TypeError) as error:
                operator.confirmed_paths = ()
                return Error(Fault.of(BlenderReason.REFUSED, operator.bl_idname, error))

        def asked(operator: _Saving) -> Outcome[Flags] | None:
            """Asks once before files are replaced, and nothing where none are or that was answered."""
            if operator.confirmed_paths or destinations is None or not operator.options.is_invoke or operator.options.is_repeat:
                return None
            paths = written(operator)
            match _present(paths):
                case Ok(()):
                    return None
                case Ok(found):
                    return replaced(operator, paths, found)
                case Error(error):
                    return Error(Fault.of(Reason.UNREADABLE, paths, error))

        def extension(operator: bpy.types.Operator) -> str:
            return (self.extensions if _is_stated(self.extensions) else self.extensions(body.properties(operator)))[0]

        def opened(operator: _Saving, context: bpy.types.Context, event: bpy.types.Event) -> Outcome[Flags]:
            show: Callable[[bpy.types.Context, bpy.types.Event], Flags] = MethodType(ExportHelper.invoke, operator)
            return Ok(show(context, event))

        unchecked = {"check_existing": bpy.props.BoolProperty(default=False, options={"HIDDEN", "SKIP_SAVE"})} if destinations is not None else {}
        members = {"filename_ext": property(extension)}
        return (_browser(body, base, _Saving, written, opened, asked, native=ExportHelper, members=members, properties={"filter_glob": _globbed(self.extensions), **unchecked}),)


class FileHandler(msgspec.Struct, frozen=True, kw_only=True):
    """Operators that read and write files of some suffixes, offered for files dropped on Blender and for collections.

    `drop` names the editors that take a dropped file, or tests the context. Blender asks which handler to use when two take one file,
    so an `exclusive` handler takes its suffixes away from the add-on's others.
    """

    key: Identifier
    extensions: tuple[str, ...]
    importing: OperatorType | None = None
    exporting: OperatorType | None = None
    drop: "frozenset[rna_enums.SpaceTypeItems] | Callable[[bpy.types.Context], bool]" = poll_file_object_drop
    collection_import: bool = False
    exclusive: bool = False
    label: str = ""

    def declarations(self, addon: Addon, /) -> Declarations:
        """Register the operators, then the handler over the suffixes no exclusive one took."""
        drop = self.drop

        def poll_drop(_cls: type[bpy.types.FileHandler], context: bpy.types.Context) -> bool:
            return (context.area is not None and context.area.type in drop) if isinstance(drop, frozenset) else drop(context)

        def classes() -> Outcome[tuple[type[bpy.types.FileHandler], ...]]:
            taken = frozenset(suffix for key, suffixes in EXCLUSIVE[addon].items() if key != self.key for suffix in suffixes)
            handler = native_class(
                bpy.types.FileHandler,
                addon.name(bpy.types.FileHandler, self.key),
                bl_label=self.label or label(self.key),
                bl_file_extensions=";".join(suffix for suffix in self.extensions if suffix not in taken),
                bl_collection_import_enabled=self.collection_import,
                bl_import_operator=None if self.importing is None else self.importing.idname(addon),
                bl_export_operator=None if self.exporting is None else self.exporting.idname(addon),
                poll_drop=None if self.importing is None else classmethod(poll_drop),
            )
            return Ok((handler,))

        return (*(operator for operator in (self.importing, self.exporting) if operator is not None), EXCLUSIVE, *((self._claimed(addon),) if self.exclusive else ()), Interface(classes))

    @contextmanager
    def _claimed(self, addon: Addon, /) -> Generator[Outcome[None]]:
        claims = EXCLUSIVE[addon]
        claims[self.key] = self.extensions
        try:
            yield Ok(None)
        finally:
            del claims[self.key]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _browser[T: bpy.types.PropertyGroup, O: bpy.types.Operator](
    body: Body[T],
    base: type[bpy.types.Operator],
    helper: type[O],
    choose: Callable[[O], tuple[Path, ...]],
    open_browser: Callable[[O, bpy.types.Context, bpy.types.Event], Outcome[Flags]],
    ask: Callable[[O], Outcome[Flags] | None] = lambda _operator: None,
    /,
    *,
    properties: dict[str, bpy.props._PropertyDeferred],
    members: dict[str, object] | None = None,
    native: type[ImportHelper | ExportHelper] | None = None,
) -> type[bpy.types.Operator]:
    """Derives the class whose browser gives the function its paths, `ask` opening another popup before it runs."""
    check = body.definition.check

    def checked(operator: O, context: bpy.types.Context) -> bool:
        browser = native is not None and bool(MethodType(native.check, operator)(context))
        return browser | (check(body.call(operator, context)) if check is not None else False)

    def execute(operator: O, context: bpy.types.Context) -> Flags:
        """Tests the condition again in the editor the browser returns to."""

        def ran(_: None) -> Outcome[Flags]:
            if (asking := ask(operator)) is not None:
                return asking
            paths = Ok(choose(operator)).filter_with(bool, lambda _: Fault.of(Reason.UNMET, body.definition.label, member="chosen file"))
            return Ok(body.finished(operator, paths.bind(partial(body.performed, operator, context))))

        condition = body.definition.condition if operator.options.is_invoke else None
        return body.reported(operator, (Ok(None) if condition is None else condition.check(context)).bind(ran))

    callbacks = {"check": checked} if native is not None else {}
    mixins = (native, helper) if native is not None else (helper,)
    return body.derived(base, {**(members or {}), **callbacks, "execute": execute, "invoke": body.invoking(open_browser)}, *mixins, properties=properties)


def _selected_paths(filename: str, directory: str = "", files: Iterable[bpy.types.OperatorFileListElement] = (), /) -> tuple[Path, ...]:
    path = Path(bpy.path.abspath(filename)) if filename else None
    folder = Path(bpy.path.abspath(directory)) if directory else (path or Path()).parent
    return tuple(folder / item.name for item in files if item.name) or ((path,) if path is not None else ())


def _is_stated[T: bpy.types.PropertyGroup](extensions: tuple[str, *tuple[str, ...]] | Callable[[T], tuple[str, *tuple[str, ...]]], /) -> TypeIs[tuple[str, *tuple[str, ...]]]:
    return isinstance(extensions, tuple)


def _globbed[T: bpy.types.PropertyGroup](extensions: tuple[str, ...] | Callable[[T], tuple[str, ...]], /) -> bpy.props._PropertyDeferred:
    """File browser `filter_glob` property over the extensions stated or chosen by the properties."""

    def glob(properties: T) -> str:
        return ";".join(f"*{extension}" for extension in (extensions if isinstance(extensions, tuple) else extensions(properties)))

    return bpy.props.StringProperty(options={"HIDDEN", "SKIP_SAVE"}, get=glob)


@catch(exception=OSError)
def _present(paths: tuple[Path, ...], /) -> tuple[Path, ...]:
    """Returns the paths that exist, raising on stat refusal."""
    return tuple(path for path in paths if path.exists(follow_symlinks=False))


# --- [COMPOSITION] ----------------------------------------------------------------------

EXCLUSIVE: Final = Resource[dict[Identifier, tuple[str, ...]]](made=lambda _addon: nullcontext({}))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FileHandler", "OpenFiles", "OpenFolder", "SaveFile"]
