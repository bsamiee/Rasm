"""Extension registration and reverse release across ordered Blender acquisition bands."""

from collections.abc import Generator, Iterable
from contextlib import AbstractContextManager, contextmanager, ExitStack
from functools import partial
from itertools import chain
from typing import Protocol, runtime_checkable, TypeIs

import bpy
from expression import Error, Ok, option
from expression.extra.result import catch

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Acquisition, each, Tier
from rasm.addons.registration.classes import entered
from rasm.addons.registration.imports import ownership_merge
from rasm.addons.registration.registries import ManualMap, mapped
from rasm.datablocks.errors import BlenderReason, report
from rasm.datablocks.ids.ownership import OwnedIds
from rasm.datablocks.rna.structs import context_member
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

_EAGER = (Tier.GROUPS, Tier.ATTACHMENTS, Tier.RESOURCES)
_BANDS: dict[type, Tier] = {
    bpy.types.PropertyGroup: Tier.GROUPS,
    bpy.types.AddonPreferences: Tier.PREFERENCES,
    bpy.types.KeyConfigPreferences: Tier.PREFERENCES,
    bpy.types.Operator: Tier.OPERATORS,
    bpy.types.Macro: Tier.OPERATORS,
    bpy.types.bpy_struct: Tier.INTERFACE,
}

# --- [TYPES] ----------------------------------------------------------------------------

type Declaration = Registrable | OwnedIds | _Held
type Acquisitions = tuple[Declaration | type | tuple[Tier, Acquisition], ...]
type RegistrationRow = Declaration | Gathering | type | tuple[Tier, Acquisition]
type _Answer = Acquisitions | Outcome[Acquisitions] | AbstractContextManager[Acquisitions | Outcome[Acquisitions]]


@runtime_checkable
class Registrable(Protocol):
    """Row building its acquisitions under extension identity."""

    def acquisitions(self, identity: Identity, /) -> _Answer:
        """Declare the registrations required by this extension member."""
        ...


@runtime_checkable
class Dependent(Protocol):
    """Row whose build reads declarations the scope builds before every row."""

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """List declarations that must be registered first."""
        ...


@runtime_checkable
class Gathering(Protocol):
    """Row building its acquisitions over every declaration the scope built before it."""

    def gathered(self, identity: Identity, declared: "tuple[Declaration | Gathering, ...]", /) -> _Answer:
        """Builds acquisitions over the declarations of every other row, in build order."""


@runtime_checkable
class _Held(Protocol):
    @property
    def tier(self) -> Tier: ...

    def held(self, identity: Identity, /) -> AbstractContextManager[Outcome[None]]: ...


class Registration:
    """Register and unregister callbacks of one extension over its rows, rebuilt on each registration.

    Prerequisites precede their rows, resources are held once built, and gathering rows build last.
    Equal declarations build once, each class acquires in the band of its host base, and a manifest website registers a `ManualMap` over the extension.
    Host registration raises rendered faults after partial acquisitions release; scoped registration returns typed faults.
    """

    __slots__ = ("_held", "package", "rows")

    def __init__(self, package: str, rows: tuple[RegistrationRow, ...], /) -> None:
        """Collect the declarations owned by the extension package."""
        self.package, self.rows, self._held = package, rows, ExitStack()

    def register(self) -> None:
        """Holds the acquired scope until unregister, raising rendered registration faults after cleanup."""
        with ExitStack() as stack:
            match stack.enter_context(self.opened()):
                case Error(faults):
                    raise RuntimeError("\n".join(text for _, text in tuple(map(report, faults))))
                case Ok():
                    self._held.push(stack.pop_all())

    @contextmanager
    def opened(self) -> Generator[Outcome[Identity]]:
        """Yields the acquired identity or registration faults, releasing acquisitions in reverse at scope exit."""
        with ExitStack() as stack:

            def acquired(identity: Identity) -> Outcome[Identity]:
                return (
                    catch(stack.enter_context, exception=OSError)(identity.telemetry)
                    .map_error(partial(Fault.of, Reason.UNWRITABLE, identity.folder))
                    .map(lambda _: stack.enter_context(identity.scheduler))
                    .bind(lambda _: self._installed(stack, identity))
                    .map(lambda _: identity)
                )

            result = Identity.read(self.package).bind(acquired)
            if result.is_error():
                stack.close()
            yield result

    def _installed(self, stack: ExitStack, identity: Identity, /) -> Outcome[None]:
        stack.callback(lambda: context_member(bpy.context, bpy.types.WindowManager).to_option().map(lambda manager: manager.keyconfigs.update(keep_properties=True)))
        scopes = {band: stack.enter_context(ExitStack()) for band in Tier}
        pending: dict[Tier, list[Acquisition]] = {band: [] for band in Tier}
        installed = dict.fromkeys(Tier, 0)
        groups: dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]] = {}
        declared: list[Declaration | Gathering] = []
        building: set[int] = set()

        def acquired(band: Tier) -> Outcome[None]:
            items, mark = pending[band], installed[band]
            return Ok(None) if mark == len(items) else entered(identity, scopes[band], tuple(items[mark:]), scoped_groups=groups).map(lambda _: installed.update({band: len(items)}))

        def prepared(rows: Iterable[RegistrationRow]) -> Outcome[None]:
            return each(built, rows).bind(lambda _: each(acquired, _EAGER))

        def queued(band: Tier, item: Acquisition) -> Outcome[None]:
            items = pending[band]
            if item not in items:
                items.append(item)
            return Ok(None)

        def built(row: RegistrationRow) -> Outcome[None]:
            match row:
                case type() as cls:
                    tier = next((_BANDS[base] for base in cls.__mro__ if base in _BANDS), None)
                    return option.of_optional(tier).to_result_with(lambda: Fault.of(Reason.ABSENT, cls, member="registrable host base")).bind(lambda found: queued(found, cls))
                case _Held() | OwnedIds() | Gathering() | Registrable():
                    return resolved(row)
                case band, item:
                    return queued(band, item)

        def resolved(row: Declaration | Gathering) -> Outcome[None]:
            match row:
                case _ if row in declared:
                    return Ok(None)
                case _ if id(row) in building:
                    return Error(Fault.of(BlenderReason.UNREGISTERED, type(row).__name__, member="cyclic declaration prerequisites"))
                case _:
                    building.add(id(row))
                    try:
                        return prepared(prerequisites_of(row)).bind(lambda _: expanded(row))
                    finally:
                        building.remove(id(row))

        def expanded(row: Declaration | Gathering) -> Outcome[None]:
            match row:
                case _Held() as event:
                    answer: _Answer = ((event.tier, event.held(identity)),)
                case OwnedIds() as ownership:
                    answer = ownership_merge(ownership, identity)
                case Gathering() as gathering:
                    answer = gathering.gathered(identity, tuple(declared))
                case Registrable() as registrable:
                    answer = registrable.acquisitions(identity)

            declared.append(row)
            held = stack.enter_context(answer) if _is_scope(answer) else answer
            rows: Outcome[Acquisitions] = Ok(held) if isinstance(held, tuple) else held
            return rows.bind(prepared)

        manual = option.of_optional(identity.manifest.website).map(lambda url: ManualMap(hook=partial(mapped, identity, url), subject=url))
        classes = tuple(row for row in self.rows if isinstance(row, type))
        rows = sorted((row for row in self.rows if not isinstance(row, type)), key=lambda row: isinstance(row, Gathering))
        prerequisites = chain.from_iterable(map(prerequisites_of, rows))
        return each(built, (*classes, *manual.to_list(), *prerequisites, *rows)).bind(lambda _: each(acquired, Tier))

    def unregister(self) -> None:
        """Releases this extension's native acquisitions."""
        self._held.close()


# --- [OPERATIONS] -----------------------------------------------------------------------


def _is_scope(answer: _Answer, /) -> TypeIs[AbstractContextManager[Acquisitions | Outcome[Acquisitions]]]:
    return isinstance(answer, AbstractContextManager)


def acquired_rows(rows: Iterable[object]) -> tuple[Declaration, ...]:
    """Returns prerequisites of rows that register nothing, then the rows that register."""
    held = tuple(rows)
    return (
        *(declaration for row in held if isinstance(row, Dependent) and not isinstance(row, Registrable | OwnedIds) for declaration in row.prerequisites),
        *(row for row in held if isinstance(row, Registrable | OwnedIds)),
    )


def prerequisites_of(row: object, /) -> tuple[Declaration, ...]:
    """Declarations a dependent row reads, none for any other row."""
    return row.prerequisites if isinstance(row, Dependent) else ()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Acquisitions", "Declaration", "Dependent", "Gathering", "Registrable", "Registration", "RegistrationRow", "acquired_rows"]
