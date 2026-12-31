"""Composable requirements over live Blender RNA and application state."""

from abc import abstractmethod
from itertools import chain
from typing import Final, override, Self, TYPE_CHECKING

import bpy
from expression import Ok, option
import msgspec

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, context_member, RnaOwner
from rasm.datablocks.rna.values import Value
from rasm.records.faults import accumulated, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal.rna_enums import WmJobTypeItems

# --- [TYPES] ----------------------------------------------------------------------------


class Condition(msgspec.Struct, frozen=True, kw_only=True):
    """Requirement holding over context and an optional item, composed by `&`, `|` and `~`, its message the phrase an unmet fault states."""

    @property
    @abstractmethod
    def message(self) -> str:
        """Requirement phrase over the case fields."""

    @property
    def opposed(self) -> str:
        """Phrase of the negated requirement."""
        return f"no {self.message}"

    @abstractmethod
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        """Whether requirement holds over context, item supplying the owner first."""

    def check(self, context: bpy.types.Context, item: BpyStruct | None = None) -> Outcome[None]:
        """Returns unmet fault holding the requirement phrase."""
        return Ok(None).filter_with(lambda _: self.holds(context, item), lambda _: Fault.of(Reason.UNMET, context if item is None else item, member=self.message))

    def __and__(self, other: "Condition") -> "Condition":
        """Conjunction of this and other requirement."""
        return Joined.of(self, other, every=True)

    def __or__(self, other: "Condition") -> "Condition":
        """Disjunction of this and other requirement."""
        return Joined.of(self, other, every=False)

    def __invert__(self) -> "Condition":
        """Negation of this requirement."""
        return self.condition if isinstance(self, Not) else Not(condition=self)


# --- [CHECKS]


class Equals[P: bpy.types.Property = bpy.types.Property](Condition, frozen=True, kw_only=True):
    """Property equal to one of the accepted values, True when none is given."""

    descriptor: Descriptor[P]
    accepted: tuple[Value, ...] = (True,)

    @property
    @override
    def message(self) -> str:
        return f"{self.descriptor.prop.name} {self.shown}"

    @property
    @override
    def opposed(self) -> str:
        return f"{self.descriptor.prop.name} other than {self.shown}"

    @property
    def shown(self) -> str:
        """Accepted values as display text."""
        return " or ".join(map(self.descriptor.shown, self.accepted))

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        return self.descriptor.owner_of(context, item).map(self.descriptor.read).filter(lambda held: any(self.descriptor.equal(held, value) for value in self.accepted)).is_some()


class Present(Condition, frozen=True, kw_only=True):
    """Pointer holding target."""

    descriptor: Descriptor[bpy.types.PointerProperty]

    @property
    @override
    def message(self) -> str:
        return self.descriptor.prop.name

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        return self.descriptor.owner_of(context, item).bind(lambda owner: option.of_optional(getattr(owner, self.descriptor.identifier))).is_some()


class Contains(Condition, frozen=True, kw_only=True):
    """Collection with bounded count of `where` matches."""

    collection: Descriptor
    least: int = 1
    most: int | None = None
    where: Condition | None = None

    @property
    @override
    def message(self) -> str:
        items = self.collection.prop.name if self.where is None else f"{self.collection.prop.name} ({self.where.message})"
        return f"{self.least} or more {items}" if self.most is None else f"{self.least} to {self.most} {items}"

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        def bounded(owner: RnaOwner, /) -> bool:
            values = getattr(owner, self.collection.identifier)
            size = len(values) if self.where is None else sum(self.where.holds(context, value) for value in values)
            return self.least <= size and (self.most is None or size <= self.most)

        return self.collection.owner_of(context, item).map(bounded).default_value(value=False)


class JobRunning(Condition, frozen=True, kw_only=True):
    """Job of a kind running, `~` holding while none runs."""

    kind: "WmJobTypeItems"

    @property
    @override
    def message(self) -> str:
        return f"running {self.kind} job"

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        return bpy.app.is_job_running(self.kind)


class AddonEnabled(Condition, frozen=True, kw_only=True):
    """Enabled extension or add-on module."""

    module: str

    @property
    @override
    def message(self) -> str:
        return f"enabled {self.module} extension"

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        return context_member(context, bpy.types.Preferences).to_option().map(lambda preferences: self.module in preferences.addons).default_value(value=False)


# --- [COMBINATORS]


class Not(Condition, frozen=True, kw_only=True):
    """Negation of another requirement."""

    condition: Condition

    @property
    @override
    def message(self) -> str:
        return self.condition.opposed

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        return not self.condition.holds(context, item)


class Joined(Condition, frozen=True, kw_only=True):
    """Requirements that hold together, or one of them with `every` off."""

    conditions: tuple[Condition, ...]
    every: bool

    @classmethod
    def of(cls, *conditions: Condition, every: bool) -> Self:
        """Joins requirements, those of another join of the kind beside the rest."""
        return cls(conditions=tuple(chain.from_iterable(held.conditions if isinstance(held, Joined) and held.every is every else (held,) for held in conditions)), every=every)

    @property
    @override
    def message(self) -> str:
        return (" and " if self.every else " or ").join(member.message for member in self.conditions)

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        return (all if self.every else any)(member.holds(context, item) for member in self.conditions)

    @override
    def check(self, context: bpy.types.Context, item: BpyStruct | None = None) -> Outcome[None]:
        return accumulated(member.check(context, item) for member in self.conditions).map(lambda _: None) if self.every else super().check(context, item)


# --- [COMPOSITION] ----------------------------------------------------------------------

ACTIVE_OBJECT: Final = Present(descriptor=Descriptor.of(bpy.types.ViewLayer, "objects.active", bpy.types.PointerProperty))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ACTIVE_OBJECT", "AddonEnabled", "Condition", "Contains", "Equals", "JobRunning", "Present"]
