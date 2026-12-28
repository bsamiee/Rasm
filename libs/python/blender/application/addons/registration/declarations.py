"""Registration of an extension's declarations and their release in reverse order."""

from collections import defaultdict
from collections.abc import Callable, Generator, Iterable
from contextlib import AbstractContextManager, contextmanager, ExitStack
from enum import auto, Enum
from functools import partial
from itertools import chain
import logging
import sys
from typing import Final, override, Protocol, runtime_checkable, TypeIs

import bpy
from expression import Error, Ok
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.drawing.shaders import release_shaders
from rasm.addons.lifecycle.callbacks import Handler, Subscription, Timer
from rasm.addons.lifecycle.logs import Log
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.registration.classes import entered, Groups, Interface
from rasm.datablocks.errors import BlenderReason, report
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import OwnedIds, OwnershipTag, Persistence
from rasm.datablocks.rna.structs import context_member
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.fields import Identifier

# --- [TYPES] ----------------------------------------------------------------------------

type Declaration = Registrable | Gathering | Dependent | Handler | Subscription | Timer | Interface | OwnedIds | type | AbstractContextManager[Outcome[None]] | Callable[[Addon], _Answer]
type Declarations = tuple[Declaration, ...]
type _Answer = Declarations | Outcome[Declarations] | AbstractContextManager[Declarations | Outcome[Declarations]]
type _Entry = type | Interface | AbstractContextManager[Outcome[None]]


@runtime_checkable
class Registrable(Protocol):
    """Value standing for further declarations, which may bind what the add-on already registered.

    It returns them, or a context manager yielding them that holds state for as long as they stay registered.
    """

    def declarations(self, addon: Addon, /) -> _Answer:
        """Return what registers in the value's place."""
        ...


@runtime_checkable
class Dependent(Protocol):
    """Value whose prerequisites register before it, and before its own declarations are asked for."""

    @property
    def prerequisites(self) -> Declarations:
        """What must be registered first."""
        ...


@runtime_checkable
class Gathering(Protocol):
    """Value whose declarations depend on every other one of the add-on, such as a preferences page over all settings forms."""

    def gathered(self, addon: Addon, declared: Declarations, /) -> _Answer:
        """Return what registers in the value's place, given what every other declaration came to."""
        ...


class Keyed(msgspec.Struct, frozen=True, kw_only=True):
    """Declaration of native classes named by a key, equal to another of its type that declares the same ones, whatever functions either holds."""

    key: Identifier

    @property
    def identity(self) -> object:
        """What tells the declared classes from those of another declaration of the type."""
        return self.key

    @override
    def __eq__(self, other: object) -> bool:
        """Whether the other declares the same classes."""
        return isinstance(other, Keyed) and type(other) is type(self) and other.identity == self.identity

    @override
    def __hash__(self) -> int:
        return hash((type(self), self.key))


class _Stage(Enum):
    """Classes and host state waiting until every declaration is known, in registration order."""

    PREFERENCES = auto()
    OPERATORS = auto()
    INTERFACE = auto()
    CALLBACKS = auto()

    @classmethod
    def of(cls, kind: type, /) -> "_Stage":
        """Return the stage of a native class other than a property group, which registers where it is declared."""
        return (
            cls.PREFERENCES
            if issubclass(kind, bpy.types.AddonPreferences | bpy.types.KeyConfigPreferences)
            else cls.OPERATORS
            if issubclass(kind, bpy.types.Operator | bpy.types.Macro)
            else cls.INTERFACE
        )


class Registration:
    """`register` and `unregister` of one extension over its declarations, native classes and context managers among them.

    What needs the add-on it runs under, such as a handler that reads settings, comes from a function of the add-on returning declarations.
    Settings and resources register as they are reached, then preferences, operators, interface classes with shortcuts, and last the callbacks.
    Equal declarations register once. A refusal is logged and releases everything registered before it, `register` raising its faults and `opened` returning them.
    """

    __slots__ = ("declarations", "log", "package")

    def __init__(self, package: str, declarations: Declarations, /, *, log: type[Log] = Log) -> None:
        """Take the extension's `__name__`, its declarations and the log it writes, `Telemetry` for one with spans."""
        self.package, self.declarations, self.log = package, declarations, log

    def register(self) -> None:
        """Register the declarations until `unregister`, first releasing what the package still holds.

        Reload Scripts runs an extension's `__init__.py` again and makes a second registration of it, which releases what the first one registered.

        Raises:
            RuntimeError: The faults of what was refused, which Blender shows where the extension was enabled.
        """
        self.unregister()
        with ExitStack() as stack:
            match stack.enter_context(self.opened()):
                case Error(faults):
                    raise RuntimeError("\n".join(report(fault)[1] for fault in faults))
                case Ok():
                    vars(sys.modules[self.package])[self.unregister.__qualname__] = stack.pop_all()

    @contextmanager
    def opened(self) -> Generator[Outcome[Addon]]:
        """Yield the enabled add-on, or the faults that refused it, releasing everything at scope exit."""
        with ExitStack() as stack:

            def acquired(addon: Addon) -> Outcome[Addon]:
                def installed(_: Log) -> Outcome[Addon]:
                    stack.enter_context(addon.log.logging_raises())
                    stack.enter_context(addon.scheduler)
                    answer = self._installed(stack, addon).map(lambda _: addon)
                    addon.log.record(answer.swap().default_value(()), level=logging.WARNING)
                    return answer

                return catch(stack.enter_context, exception=OSError)(addon.log).map_error(partial(Fault.of, Reason.UNWRITABLE, addon.folder)).bind(installed)

            result = Addon.read(self.package, log=self.log).bind(acquired)
            if result.is_error():
                stack.close()
            yield result

    def _installed(self, stack: ExitStack, addon: Addon, /) -> Outcome[None]:
        stack.callback(lambda: context_member(bpy.context, bpy.types.WindowManager).map(lambda manager: manager.keyconfigs.update(keep_properties=True)))
        stack.callback(release_shaders)
        settings = stack.enter_context(ExitStack())
        stages = {stage: stack.enter_context(ExitStack()) for stage in _Stage}
        waiting: dict[_Stage, dict[_Entry, None]] = {stage: {} for stage in _Stage}
        groups: Groups = {}
        declared: list[Declaration] = []
        expanding: set[int] = set()

        def expanded(declarations: Iterable[Declaration]) -> Outcome[None]:
            held = tuple(declarations)
            forms = tuple(item for item in held if isinstance(item, type) and issubclass(item, bpy.types.PropertyGroup))
            return entered(addon, settings, forms, groups).bind(lambda _: completed(map(reached, held))).map(lambda _: None)

        def reached(item: Declaration) -> Outcome[None]:
            if _is_held(item):
                return settings.enter_context(item)
            match item:
                case type() as kind:
                    if not issubclass(kind, bpy.types.PropertyGroup):
                        waiting[_Stage.of(kind)][kind] = None
                    return Ok(None)
                case Interface():
                    waiting[_Stage.INTERFACE][item] = None
                    return Ok(None)
                case _ if item in declared:
                    return Ok(None)
                case _ if id(item) in expanding:
                    return Error(Fault.of(BlenderReason.UNREGISTERED, type(item).__name__, "it is among its own prerequisites"))
                case _:
                    expanding.add(id(item))
                    try:
                        return expanded(item.prerequisites if isinstance(item, Dependent) else ()).bind(lambda _: resolved(item))
                    finally:
                        expanding.remove(id(item))

        def resolved(item: Registrable | Gathering | Dependent | Handler | Subscription | Timer | OwnedIds | Callable[[Addon], _Answer]) -> Outcome[None]:
            answer: _Answer = ()
            match item:
                case Handler() | Subscription() | Timer():
                    waiting[_Stage.CALLBACKS][item.held(addon)] = None
                case OwnedIds():
                    answer = _merged_imports(item, addon)
                case Gathering():
                    answer = item.gathered(addon, tuple(declared))
                case Registrable():
                    answer = item.declarations(addon)
                case _ if _is_made(item):
                    answer = item(addon)
                case _:
                    pass
            declared.append(item)
            held = stack.enter_context(answer) if _is_scope(answer) else answer
            return (Ok(held) if isinstance(held, tuple) else held).bind(expanded)

        def staged(stage: _Stage) -> Outcome[None]:
            return entered(addon, stages[stage], tuple(waiting[stage]), groups)

        gathering = tuple(item for item in self.declarations if isinstance(item, Gathering))
        others = tuple(item for item in self.declarations if not isinstance(item, Gathering))
        first = chain.from_iterable(item.prerequisites for item in others if isinstance(item, Dependent))
        return (
            expanded((*(item for item in others if isinstance(item, type)), *first))
            .bind(lambda _: expanded(others))
            .bind(lambda _: expanded(gathering))
            .bind(lambda _: completed(map(staged, _Stage)))
            .map(lambda _: None)
        )

    def unregister(self) -> None:
        """Release everything the extension registered. Its module holds that, as Reload Scripts can run the module again without a release."""
        if isinstance(held := vars(sys.modules[self.package]).pop(self.unregister.__qualname__, None), ExitStack):
            held.close()


# --- [OPERATIONS] -----------------------------------------------------------------------


def _is_held(item: Declaration, /) -> TypeIs[AbstractContextManager[Outcome[None]]]:
    return isinstance(item, AbstractContextManager)


def _is_made(item: object, /) -> TypeIs[Callable[[Addon], _Answer]]:
    return callable(item)


def _is_scope(answer: _Answer, /) -> TypeIs[AbstractContextManager[Declarations | Outcome[Declarations]]]:
    return isinstance(answer, AbstractContextManager)


def declared_by(items: Iterable[object], /) -> Declarations:
    """Return the items that declare something, leaving out draw functions, native operators and other plain values."""
    return tuple(item for item in items if isinstance(item, Registrable | Gathering | Dependent | OwnedIds))


# --- [IMPORTS]


@contextmanager
def _merging(addon: Addon, /) -> Generator[defaultdict[type[bpy.types.ID], list[Identifier]]]:
    """Watches imports for data-blocks the file has already, and gives their users the one it had. Yields the keys watched by type."""
    rows: defaultdict[type[bpy.types.ID], list[Identifier]] = defaultdict(list)

    def merged(context: bpy.types.BlendImportContext) -> Outcome[None]:
        database = bpy.data
        imported = frozenset(item.id for item in context.import_items if item.id is not None and item.id.library is None)
        kinds = frozenset(kind for block in imported for kind in type(block).__mro__)
        duplicates = tuple(
            (block, keeper)
            for kind, keys in rows.items()
            if kind in kinds
            for local in (tuple((block, mark) for block, mark in OwnershipTag.local(database, addon.manifest.id, kind) if mark.key in keys),)
            for keepers in ({mark: block for block, mark in sorted(local, key=lambda pair: pair[0].session_uid, reverse=True)},)
            for block, mark in local
            if block in imported and block != (keeper := keepers[mark])
        )

        for block, keeper in duplicates:
            block.user_remap(keeper)
        return remove_ids(tuple(dict.fromkeys(block for block, _ in duplicates)), data=database).map(lambda _: None)

    with Handler(bpy.app.handlers.blend_import_post, merged).held(addon):
        yield rows


def _merged_imports(ownership: OwnedIds, addon: Addon, /) -> Declarations:
    """Keeps one local data-block per mark after a link or an append brings another, for blocks saved with the file and held once."""
    if not ownership.single or ownership.persistence is Persistence.RUNTIME:
        return ()

    @contextmanager
    def held() -> Generator[Outcome[None]]:
        rows = _IMPORTS[addon]
        keys = rows[ownership.kind]
        keys.append(ownership.key)
        try:
            yield Ok(None)
        finally:
            keys.remove(ownership.key)
            if not keys:
                del rows[ownership.kind]

    return _IMPORTS, held()


# --- [COMPOSITION] ----------------------------------------------------------------------

_IMPORTS: Final = Resource(made=_merging)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Declaration", "Declarations", "Registration"]
