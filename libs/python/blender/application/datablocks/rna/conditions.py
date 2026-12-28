"""Composable requirements over live Blender RNA and application state."""

from abc import abstractmethod
from typing import Final, override, TYPE_CHECKING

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

    @abstractmethod
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        """Whether requirement holds over context, item supplying the owner first."""

    @property
    @abstractmethod
    def message(self) -> str:
        """Requirement phrase over the case fields."""

    @property
    def opposed(self) -> str:
        """Phrase of the negated requirement."""
        return f"opposite of {self.message}"

    def check(self, context: bpy.types.Context, item: BpyStruct | None = None) -> Outcome[None]:
        """Returns unmet fault holding the requirement phrase."""
        return Ok(None).filter_with(lambda _: self.holds(context, item), lambda _: Fault.of(Reason.UNMET, context if item is None else item, member=self.message))

    def __and__(self, other: "Condition") -> "AllOf":
        """Conjunction of this and other requirement."""
        return AllOf(conditions=(self, other))

    def __or__(self, other: "Condition") -> "AnyOf":
        """Disjunction of this and other requirement."""
        return AnyOf(conditions=(self, other))

    def __invert__(self) -> "Condition":
        """Negation of this requirement."""
        return Not(condition=self)


class Equals[P: bpy.types.Property = bpy.types.Property](Condition, frozen=True, kw_only=True):
    """Property equal to one of the accepted values, True when none is given."""

    descriptor: Descriptor[P]
    accepted: tuple[Value, ...] = (True,)

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        return self.descriptor.owner_of(context, item).map(self.descriptor.read).filter(lambda held: any(self.descriptor.equal(held, value) for value in self.accepted)).is_some()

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


class Present(Condition, frozen=True, kw_only=True):
    """Pointer holding target."""

    descriptor: Descriptor[bpy.types.PointerProperty]

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        return self.descriptor.owner_of(context, item).bind(lambda owner: option.of_optional(getattr(owner, self.descriptor.prop.identifier))).is_some()

    @property
    @override
    def message(self) -> str:
        return self.descriptor.prop.name

    @property
    @override
    def opposed(self) -> str:
        return f"no {self.descriptor.prop.name}"


class Not(Condition, frozen=True, kw_only=True):
    """Negation of another requirement."""

    condition: Condition

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        return not self.condition.holds(context, item)

    @property
    @override
    def message(self) -> str:
        return self.condition.opposed


class Count(Condition, frozen=True, kw_only=True):
    """Collection with bounded count of `where` matches."""

    collection: Descriptor
    least: int = 1
    most: int | None = None
    where: Condition | None = None

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        def bounded(owner: RnaOwner, /) -> bool:
            size = sum(self.where is None or self.where.holds(context, value) for value in getattr(owner, self.collection.prop.identifier))
            return self.least <= size <= (size if self.most is None else self.most)

        return self.collection.owner_of(context, item).map(bounded).default_value(value=False)

    @property
    @override
    def message(self) -> str:
        items = self.collection.prop.name if self.where is None else f"{self.collection.prop.name} ({self.where.message})"
        return f"at least {self.least} {items}" if self.most is None else f"{self.least} to {self.most} {items}"


class JobRunning(Condition, frozen=True, kw_only=True):
    """Job of a kind running, `~` holding while none runs."""

    kind: "WmJobTypeItems"

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        return bpy.app.is_job_running(self.kind)

    @property
    @override
    def message(self) -> str:
        return f"running {self.kind} job"

    @property
    @override
    def opposed(self) -> str:
        return f"no running {self.kind} job"


class AddonEnabled(Condition, frozen=True, kw_only=True):
    """Enabled extension or add-on module."""

    module: str

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        return context_member(context, bpy.types.Preferences).to_option().map(lambda preferences: self.module in preferences.addons).default_value(value=False)

    @property
    @override
    def message(self) -> str:
        return f"enabled {self.module} extension"


class AnyOf(Condition, frozen=True, kw_only=True):
    """Disjunction of requirements."""

    conditions: tuple[Condition, ...]

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        return any(member.holds(context, item) for member in self.conditions)

    @property
    @override
    def message(self) -> str:
        return " or ".join(member.message for member in self.conditions)

    @override
    def __or__(self, other: Condition) -> "AnyOf":
        return AnyOf(conditions=(*self.conditions, other))


class AllOf(Condition, frozen=True, kw_only=True):
    """Conjunction of requirements, checked member by member."""

    conditions: tuple[Condition, ...]

    @override
    def holds(self, context: bpy.types.Context, item: BpyStruct | None = None) -> bool:
        return all(member.holds(context, item) for member in self.conditions)

    @property
    @override
    def message(self) -> str:
        return " and ".join(member.message for member in self.conditions)

    @override
    def check(self, context: bpy.types.Context, item: BpyStruct | None = None) -> Outcome[None]:
        return accumulated(member.check(context, item) for member in self.conditions).map(lambda _: None)

    @override
    def __and__(self, other: Condition) -> "AllOf":
        return AllOf(conditions=(*self.conditions, other))


# --- [COMPOSITION] ----------------------------------------------------------------------

ACTIVE_OBJECT: Final = Present(descriptor=Descriptor.of(bpy.types.ViewLayer, "objects.active", bpy.types.PointerProperty))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ACTIVE_OBJECT", "AddonEnabled", "Condition", "Count", "Equals", "JobRunning", "Present"]
