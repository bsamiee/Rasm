"""Composable requirements over live Blender RNA and application state."""

from abc import abstractmethod
from typing import Final, override, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, option, Some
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
    def holds(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> bool:
        """Whether requirement holds over context, item supplying the owner first."""

    @property
    @abstractmethod
    def message(self) -> str:
        """Requirement phrase over the case fields."""

    @property
    def opposed(self) -> str:
        """Phrase of the negated requirement."""
        return f"opposite of {self.message}"

    def check(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> Outcome[None]:
        """Returns unmet fault holding the requirement phrase."""
        return Ok(None).filter_with(lambda _: self.holds(context, item), lambda _: Fault.of(Reason.UNMET, item.default_value(context), member=self.message))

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
    def holds(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> bool:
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
    def holds(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> bool:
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
    def holds(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> bool:
        return not self.condition.holds(context, item)

    @property
    @override
    def message(self) -> str:
        return self.condition.opposed


class Count(Condition, frozen=True, kw_only=True):
    """Collection with bounded count of `where` matches."""

    collection: Descriptor
    least: int = 1
    most: Option[int] = NOTHING
    where: Option[Condition] = NOTHING

    @override
    def holds(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> bool:
        def bounded(owner: RnaOwner, /) -> bool:
            values = getattr(owner, self.collection.prop.identifier)
            match self.where:
                case Some(condition):
                    size = sum(condition.holds(context, Some(value)) for value in values)
                case _:
                    size = sum(1 for _ in values)
            return self.least <= size <= self.most.default_value(size)

        return self.collection.owner_of(context, item).map(bounded).default_value(value=False)

    @property
    @override
    def message(self) -> str:
        items = self.where.map(lambda where: f"{self.collection.prop.name} ({where.message})").default_value(self.collection.prop.name)
        return self.most.map(lambda most: f"{self.least} to {most} {items}").default_value(f"at least {self.least} {items}")


class JobRunning(Condition, frozen=True, kw_only=True):
    """Job of a kind running, `~` holding while none runs."""

    kind: "WmJobTypeItems"

    @override
    def holds(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> bool:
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
    def holds(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> bool:
        return context_member(context, bpy.types.Preferences).to_option().map(lambda preferences: self.module in preferences.addons).default_value(value=False)

    @property
    @override
    def message(self) -> str:
        return f"enabled {self.module} extension"


class AnyOf(Condition, frozen=True, kw_only=True):
    """Disjunction of requirements."""

    conditions: tuple[Condition, ...]

    @override
    def holds(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> bool:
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
    def holds(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> bool:
        return all(member.holds(context, item) for member in self.conditions)

    @property
    @override
    def message(self) -> str:
        return " and ".join(member.message for member in self.conditions)

    @override
    def check(self, context: bpy.types.Context, item: Option[BpyStruct] = NOTHING) -> Outcome[None]:
        return accumulated(member.check(context, item) for member in self.conditions).map(lambda _: None)

    @override
    def __and__(self, other: Condition) -> "AllOf":
        return AllOf(conditions=(*self.conditions, other))


# --- [OPERATIONS] -----------------------------------------------------------------------


def satisfied(condition: Option[Condition], context: bpy.types.Context, item: Option[BpyStruct] = NOTHING, /) -> bool:
    """Whether a stated condition holds over the context and item, every context passing while none is stated."""
    return condition.map(lambda required: required.holds(context, item)).default_value(value=True)


# --- [COMPOSITION] ----------------------------------------------------------------------

ACTIVE_OBJECT: Final = Present(descriptor=Descriptor.of(bpy.types.ViewLayer, "objects.active", bpy.types.PointerProperty))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ACTIVE_OBJECT", "AddonEnabled", "AllOf", "AnyOf", "Condition", "Count", "Equals", "JobRunning", "Not", "Present", "satisfied"]
