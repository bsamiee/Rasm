"""Registration of an extension's declarations and their release in reverse order."""

from collections.abc import Generator, Iterable
from contextlib import AbstractContextManager, contextmanager, ExitStack
from enum import auto, Enum
from functools import partial
from itertools import chain
from typing import Protocol, runtime_checkable, TypeIs

import bpy
from expression import Error, Ok
from expression.extra.result import catch

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler, Subscription, Timer
from rasm.addons.lifecycle.logs import Log
from rasm.addons.registration.classes import entered, Groups, Interface
from rasm.addons.registration.imports import merged_imports
from rasm.datablocks.errors import BlenderReason, report
from rasm.datablocks.ids.ownership import OwnedIds
from rasm.datablocks.rna.structs import context_member
from rasm.records.faults import completed, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

type Declaration = Registrable | Gathering | Dependent | Handler | Subscription | Timer | Interface | OwnedIds | type | AbstractContextManager[Outcome[None]]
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
    """`register` and `unregister` of one extension over its declarations.

    Settings and resources register as they are reached, then preferences, operators, interface classes with shortcuts, and last the callbacks.
    Equal declarations register once. A refusal releases everything registered before it, `register` raising its faults and `opened` returning them.
    """

    __slots__ = ("_held", "declarations", "log", "package")

    def __init__(self, package: str, declarations: Declarations, /, *, log: type[Log] = Log) -> None:
        """Take the extension's `__name__`, its declarations and the log it writes, `Telemetry` for one with spans."""
        self.package, self.declarations, self.log, self._held = package, declarations, log, ExitStack()

    def register(self) -> None:
        """Register the declarations until `unregister`."""
        with ExitStack() as stack:
            match stack.enter_context(self.opened()):
                case Error(faults):
                    raise RuntimeError("\n".join(report(fault)[1] for fault in faults))
                case Ok():
                    self._held.push(stack.pop_all())

    @contextmanager
    def opened(self) -> Generator[Outcome[Addon]]:
        """Yield the enabled add-on, or the faults that refused it, releasing everything at scope exit."""
        with ExitStack() as stack:

            def acquired(addon: Addon) -> Outcome[Addon]:
                return (
                    catch(stack.enter_context, exception=OSError)(addon.log)
                    .map_error(partial(Fault.of, Reason.UNWRITABLE, addon.folder))
                    .map(lambda _: stack.enter_context(addon.scheduler))
                    .bind(lambda _: self._installed(stack, addon))
                    .map(lambda _: addon)
                )

            result = Addon.read(self.package, log=self.log).bind(acquired)
            if result.is_error():
                stack.close()
            yield result

    def _installed(self, stack: ExitStack, addon: Addon, /) -> Outcome[None]:
        stack.callback(lambda: context_member(bpy.context, bpy.types.WindowManager).map(lambda manager: manager.keyconfigs.update(keep_properties=True)))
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
            match item:
                case type() as kind:
                    if not issubclass(kind, bpy.types.PropertyGroup):
                        waiting[_Stage.of(kind)][kind] = None
                    return Ok(None)
                case Interface():
                    waiting[_Stage.INTERFACE][item] = None
                    return Ok(None)
                case AbstractContextManager():
                    return settings.enter_context(item)
                case _ if item in declared:
                    return Ok(None)
                case _ if id(item) in expanding:
                    return Error(Fault.of(BlenderReason.UNREGISTERED, type(item).__name__, member="cyclic declaration prerequisites"))
                case _:
                    expanding.add(id(item))
                    try:
                        return expanded(item.prerequisites if isinstance(item, Dependent) else ()).bind(lambda _: resolved(item))
                    finally:
                        expanding.remove(id(item))

        def resolved(item: Registrable | Gathering | Dependent | Handler | Subscription | Timer | OwnedIds) -> Outcome[None]:
            answer: _Answer = ()
            match item:
                case Handler() | Subscription() | Timer():
                    waiting[_Stage.CALLBACKS][item.held(addon)] = None
                case OwnedIds():
                    answer = merged_imports(item, addon)
                case Gathering():
                    answer = item.gathered(addon, tuple(declared))
                case Registrable():
                    answer = item.declarations(addon)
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
        """Release everything the extension registered."""
        self._held.close()


# --- [OPERATIONS] -----------------------------------------------------------------------


def _is_scope(answer: _Answer, /) -> TypeIs[AbstractContextManager[Declarations | Outcome[Declarations]]]:
    return isinstance(answer, AbstractContextManager)


def declared_by(items: Iterable[object], /) -> Declarations:
    """Return the items that declare something, leaving out draw functions, native operators and other plain values."""
    return tuple(item for item in items if isinstance(item, Registrable | Gathering | Dependent | OwnedIds))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Declaration", "Declarations", "Registration"]
