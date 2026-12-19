"""Operator declarations and native callbacks for extension commands."""

from abc import abstractmethod
from collections.abc import Callable, Iterable, Mapping
from functools import partial
import inspect
from pathlib import Path
from types import FunctionType, MappingProxyType, MethodType
from typing import ClassVar, override, Protocol, Self, TYPE_CHECKING, TypedDict, Unpack

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import label

from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions
from ..data.rna.conditions import Condition, polled
from ..data.rna.descriptors import Value
from ..data.rna.properties import annotated, Callbacks, declaring, hosted_annotations, rebound
from ..data.rna.snapshots import Applied, assigned
from ..errors import HostReason, rendered

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


type Draw[T] = Callable[[bpy.types.UILayout, bpy.types.Context, T, Identity], None]
type Answer = Done | Unchanged
type ReportEntry = tuple[rna_enums.WmReportItems, str]


class Invoke[T: bpy.types.PropertyGroup](Protocol):
    """Invoke form deriving the operator class from its command's class, `asks` stating whether it asks for input before the body."""

    asks: ClassVar[bool]

    def classed(self, body: "Body[T]", base: type[bpy.types.Operator], /) -> Acquisitions:
        """Builds the invoked class first among the acquisitions it holds."""
        ...


class Options[T: bpy.types.PropertyGroup](TypedDict, total=False):
    """Operator fields besides the form and body, as `Operator.of` takes them."""

    condition: Option[Condition]
    callbacks: Option[Callable[[Identity], Mapping[str, Callbacks[T]]]]
    icon: Option["rna_enums.IconItems"]
    options: frozenset["rna_enums.OperatorTypeFlagItems"]
    undo_group: Option[str]
    cursor_pending: Option["rna_enums.WindowCursorItems"]
    invoke: Option[Invoke[T]]
    seed: Option[Callable[[T, bpy.types.Event, Identity], Mapping[str, Value]]]
    draw: Option[Draw[T]]
    check: Option[Callable[[bpy.types.Operator, bpy.types.Context], bool]]
    describe: Option[Callable[[bpy.types.Context, T], str]]
    primary: Option[str]
    named: Option[Key]


# --- [MODELS] ---------------------------------------------------------------------------


class Empty(bpy.types.PropertyGroup):
    """Form of operator without properties."""


class Command(msgspec.Struct, frozen=True, kw_only=True):
    """Extension operator with poll condition, button icon, native flags, undo group, and pending cursor.

    Commands of one kind and key are one host operator and equal whatever callables they hold, a registration acquiring one twice registering it once.
    """

    # --- [STATE]

    condition: Option[Condition] = NOTHING
    icon: Option["rna_enums.IconItems"] = NOTHING
    options: frozenset["rna_enums.OperatorTypeFlagItems"] = frozenset({"UNDO"})
    undo_group: Option[str] = NOTHING
    cursor_pending: Option["rna_enums.WindowCursorItems"] = NOTHING

    # --- [IDENTITY]

    @override
    def __eq__(self, other: object) -> bool:
        """Whether other is a command of the same kind under the same key."""
        return type(other) is type(self) and other.key == self.key

    @override
    def __hash__(self) -> int:
        """Hash of the kind and key."""
        return hash((type(self), self.key))

    # --- [TEXT]

    @property
    @abstractmethod
    def key(self) -> Key:
        """Identifier the host name derives from."""

    @property
    @abstractmethod
    def description(self) -> str:
        """Tooltip text."""

    @property
    def title(self) -> str:
        """Acronym-preserving label derived from the key."""
        return label(self.key)

    @property
    def asks(self) -> bool:
        """Whether the command asks for input before it runs, its button label ending in an ellipsis."""
        return False

    # --- [REGISTRATION]

    @abstractmethod
    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Builds command registrations."""

    # --- [CLASS_MEMBERS]

    def namespace(self, name: str, /) -> dict[str, object]:
        """Returns class members with native flags, `bl_undo_group`, `bl_cursor_pending`, and poll messages."""
        options = self.options | {"REGISTER"}
        grouped = self.undo_group.is_some() or "UNDO_GROUPED" in options
        return {
            "bl_idname": name,
            "bl_label": f"{self.title}..." if self.asks else self.title,
            "bl_description": self.description,
            "bl_options": (options - {"UNDO"}) | {"UNDO_GROUPED"} if grouped else options,
            **self.undo_group.map(lambda group: {"bl_undo_group": group}).default_with(dict[str, str]),
            **self.cursor_pending.map(lambda cursor: {"bl_cursor_pending": cursor}).default_with(dict[str, str]),
            **polled(self.condition),
        }


class Done(msgspec.Struct, frozen=True, kw_only=True):
    """Body result with changes, report entries, and skipped faults."""

    notes: tuple[ReportEntry, ...] = ()
    skipped: tuple[Fault, ...] = ()

    @classmethod
    def wrote(cls, paths: Iterable[str | Path], /) -> Self:
        """Reports each written path."""
        return cls(notes=tuple(("INFO", bpy.app.translations.pgettext_rpt("Wrote {}").format(path)) for path in paths))


class Unchanged(msgspec.Struct, frozen=True, kw_only=True):
    """Body result with no change, reason reported as INFO."""

    reason: str


class Call[T: bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Body invocation with context, operator properties, chosen paths, and `Operator.options` runtime flags."""

    identity: Identity
    context: bpy.types.Context
    properties: T
    paths: tuple[Path, ...] = ()
    options: bpy.types.OperatorOptions | None = None


class BoundBody[S, T: bpy.types.PropertyGroup](msgspec.Struct, frozen=True):
    """Body running a step over what the call's identity binds, keyed and described by the step it wraps."""

    binding: Callable[[Identity], Outcome[S]]
    step: Callable[[S, Call[T]], Outcome[Answer]]

    def __call__(self, call: Call[T], /) -> Outcome[Answer]:
        """Runs the step over the binding of the calling extension."""
        return self.binding(call.identity).bind(lambda bound: self.step(bound, call))


class Operator[T: bpy.types.PropertyGroup](Command, frozen=True, kw_only=True):
    """Form group, identity-bound callbacks, body, and invoke form, keyed by the body function name unless stated."""

    # --- [STATE]

    form: type[T]
    run: Callable[[Call[T]], Outcome[Answer]]
    callbacks: Option[Callable[[Identity], Mapping[str, Callbacks[T]]]] = NOTHING
    invoke: Option[Invoke[T]] = NOTHING
    seed: Option[Callable[[T, bpy.types.Event, Identity], Mapping[str, Value]]] = NOTHING
    draw: Option[Draw[T]] = NOTHING
    check: Option[Callable[[bpy.types.Operator, bpy.types.Context], bool]] = NOTHING
    describe: Option[Callable[[bpy.types.Context, T], str]] = NOTHING
    primary: Option[str] = NOTHING
    named: Option[Key] = NOTHING

    @staticmethod
    def of[U: bpy.types.PropertyGroup](form: type[U], /, **options: Unpack[Options[U]]) -> Callable[[Callable[[Call[U]], Outcome[Answer]]], "Operator[U]"]:
        """Returns the decorator building the operator of a body over the form, every other field a keyword."""
        return lambda run: Operator(form=form, run=run, **options)

    # --- [TEXT]

    @property
    @override
    def key(self) -> Key:
        """Stated key, else the body function name."""
        return self.named.default_with(lambda: documented(self.run)[0])

    @property
    @override
    def description(self) -> str:
        """First paragraph of the body docstring."""
        return " ".join(documented(self.run)[1].split("\n\n")[0].split()).removesuffix(".")

    @property
    @override
    def asks(self) -> bool:
        """Whether the invoke form asks for input before the body runs."""
        return any(form.asks for form in self.invoke.to_list())

    # --- [REGISTRATION]

    @property
    def invoked(self) -> bool:
        """Whether placement invokes to open form or seed properties."""
        return self.invoke.is_some() or self.seed.is_some()

    @property
    def bl_property(self) -> Option[str]:
        """Primary property a search popup edits and an enum button's tooltip describes, the form's one enum while none is stated."""
        enums = tuple(name for name, definition in annotated(self.form).items() if definition.function is bpy.props.EnumProperty)
        return self.primary.or_else(Some(enums[0]) if len(enums) == 1 else NOTHING)

    @override
    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Builds scoped nested property groups and the operator class with hosted annotations without mutating `form`."""
        name, body = identity.name(bpy.types.Operator, self.key), Body(command=self, identity=identity)
        execute = body.execute
        form = self.callbacks.map(lambda callbacks: rebound(self.form, **callbacks(identity))).default_value(self.form)
        nested_groups, derived_form = declaring(identity, form, MappingProxyType({}), NOTHING, scope=f"op_{self.key}")
        nested_only = nested_groups[:-1]
        base: type[bpy.types.Operator] = type(
            name,
            (bpy.types.Operator,),
            {
                "__annotations__": hosted_annotations(derived_form),
                "execute": execute,
                **self.namespace(name),
                **self.bl_property.map(lambda member: {"bl_property": member}).default_value({}),
                **self.draw.map(lambda draw: {"draw": body.drawing(draw)}).default_value({}),
                **self.check.map(lambda callback: {"check": callback}).default_value({}),
                **self.describe.map(lambda describe: {"description": classmethod(lambda _cls, context, properties: describe(context, properties))}).default_value({}),
                **self.seed.map(lambda _: {"invoke": body.invoking(lambda operator, context, _event: Ok(execute(operator, context)))}).default_value({}),
            },
        )
        return (*nested_only, *self.invoke.map(lambda invoked: invoked.classed(body, base)).default_value((base,)))


class Body[T: bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Callbacks one operator class composes over its command."""

    # --- [STATE]

    command: Operator[T]
    identity: Identity

    # --- [HOSTS]

    @staticmethod
    def properties(operator: bpy.types.Operator, /) -> T:
        """Returns operator properties typed as the form group."""
        properties: T = operator.properties  # ty: ignore[invalid-assignment]
        return properties

    @staticmethod
    def derived(
        base: type[bpy.types.Operator], namespace: Mapping[str, object], /, *mixins: type, properties: Mapping[str, bpy.props._PropertyDeferred] = MappingProxyType({})
    ) -> type[bpy.types.Operator]:
        """Builds the concrete operator with its inherited RNA fields declared for Blender registration."""
        fields = {name: definition for form in (base, *reversed(mixins)) for name, definition in annotated(form).items()}
        return type(base.__name__, (*mixins, base), {**namespace, "__annotations__": {**fields, **properties}})

    # --- [REPORTS]

    @staticmethod
    def noted(operator: bpy.types.Operator, entries: Iterable[ReportEntry], outcome: "rna_enums.OperatorReturnItems", /) -> set["rna_enums.OperatorReturnItems"]:
        """Reports entries, returning outcome."""
        seq.iter(lambda entry: operator.report({entry[0]}, entry[1]))(entries)
        return {outcome}

    @staticmethod
    def reported(operator: bpy.types.Operator, result: Outcome[set["rna_enums.OperatorReturnItems"]], /) -> set["rna_enums.OperatorReturnItems"]:
        """Returns native flags and reports faults as a canceled operation."""
        return result.default_with(lambda faults: Body.noted(operator, rendered(faults), "CANCELLED"))

    @staticmethod
    def finished(operator: bpy.types.Operator, result: Outcome[Answer], /) -> set["rna_enums.OperatorReturnItems"]:
        """Reports body result as notes and skipped faults with FINISHED, a reason with CANCELLED, or rendered faults with CANCELLED."""
        match result.merge():
            case Done(notes=notes, skipped=skipped):
                return Body.noted(operator, (*notes, *(("WARNING", text) for _, text in rendered(skipped))), "FINISHED")
            case Unchanged(reason=reason):
                return Body.noted(operator, (("INFO", reason),), "CANCELLED")
            case tuple(faults):
                return Body.noted(operator, rendered(faults), "CANCELLED")

    # --- [EXECUTION]

    def call(self, operator: bpy.types.Operator, context: bpy.types.Context, paths: tuple[Path, ...] = (), /) -> Call[T]:
        """Captures the live arguments shared by invocation and execution."""
        return Call(identity=self.identity, context=context, properties=self.properties(operator), paths=paths, options=operator.options)

    def performed(self, operator: bpy.types.Operator, context: bpy.types.Context, paths: tuple[Path, ...] = (), /) -> Outcome[Answer]:
        """Runs the command over operator properties, chosen paths, and runtime options inside one telemetry span."""
        return self.identity.telemetry.spanned(operator.bl_idname, lambda: self.command.run(self.call(operator, context, paths)))

    def chose(self, operator: bpy.types.Operator, context: bpy.types.Context, paths: tuple[Path, ...], /) -> set["rna_enums.OperatorReturnItems"]:
        """Runs the command over the paths a browser chose and reports its result, unmet fault when no path was chosen."""
        return self.finished(operator, Ok(paths).filter_with(bool, lambda _: Fault.of(Reason.UNMET, self.command.title, member="chosen file")).bind(partial(self.performed, operator, context)))

    def browsing[O: bpy.types.Operator](
        self, chosen: Callable[[O, bpy.types.Context], Outcome[set["rna_enums.OperatorReturnItems"]]], /
    ) -> Callable[[O, bpy.types.Context], set["rna_enums.OperatorReturnItems"]]:
        """Checks the originating condition after the browser hands control back."""

        def execute(operator: O, context: bpy.types.Context) -> set["rna_enums.OperatorReturnItems"]:
            available = self.command.condition.filter(lambda _: operator.options.is_invoke).map(lambda condition: condition.check(context)).default_value(Ok(None))
            return self.reported(operator, available.bind(lambda _: chosen(operator, context)))

        return execute

    @property
    def execute(self) -> Callable[[bpy.types.Operator, bpy.types.Context], set["rna_enums.OperatorReturnItems"]]:
        """Class `execute` running the command and reporting its result."""

        def execute(operator: bpy.types.Operator, context: bpy.types.Context) -> set["rna_enums.OperatorReturnItems"]:
            return self.finished(operator, self.performed(operator, context))

        return execute

    def modal_finished(self, operator: bpy.types.Operator, context: bpy.types.Context, release: Callable[[Option[bpy.types.Context]], Outcome[None]], /) -> set["rna_enums.OperatorReturnItems"]:
        """Runs the command after a modal run, releasing the run kept on Done and rolled back otherwise."""
        match self.performed(operator, context).merge():
            case Done() as done:
                skipped = release(NOTHING).swap().default_value(())
                return self.finished(operator, Ok(msgspec.structs.replace(done, skipped=(*done.skipped, *skipped))))
            case Unchanged() as unchanged:
                return self.finished(operator, release(Some(context)).map(lambda _: unchanged))
            case tuple(faults):
                return self.noted(operator, (*rendered(faults), *release(Some(context)).map(lambda _: ()).default_with(rendered)), "CANCELLED")

    # --- [DRAWING]

    def drawing(self, drawn: Draw[T], /) -> Callable[[bpy.types.Operator, bpy.types.Context], None]:
        """Builds a host draw callback over the command's properties."""

        def draw(operator: bpy.types.Operator, context: bpy.types.Context) -> None:
            seq.iter(lambda layout: drawn(layout, context, self.properties(operator), self.identity))(option.of_optional(operator.layout).to_list())

        return draw

    # --- [INVOCATION]

    def invoking[O: bpy.types.Operator](
        self, opening: Callable[[O, bpy.types.Context, bpy.types.Event], Outcome[Iterable[str] | None]], /
    ) -> Callable[[O, bpy.types.Context, bpy.types.Event], set[str]]:
        """Returns invoke writing seed values into unset properties, then opening the form."""

        def invoke(operator: O, context: bpy.types.Context, event: bpy.types.Event) -> set[str]:
            def seeded(seed: Callable[[T, bpy.types.Event, Identity], Mapping[str, Value]]) -> Outcome[None]:
                properties = self.properties(operator)
                return assigned(properties, {(name,): value for name, value in seed(properties, event, self.identity).items() if not properties.is_property_set(name)})

            def opened(_: None) -> Outcome[Iterable[str] | None]:
                try:
                    return opening(operator, context, event)
                except (RuntimeError, TypeError) as error:
                    return Error(Fault.of(HostReason.REFUSED, operator.bl_idname, error))

            return (
                self.command.seed
                .map(seeded)
                .default_value(Ok(None))
                .bind(opened)
                .map(lambda answer: {"INTERFACE"} if answer is None else set(answer))
                .default_with(lambda faults: set(self.noted(operator, rendered(faults), "CANCELLED")))
            )

        return invoke


# --- [OPERATIONS] -----------------------------------------------------------------------


# --- [ANSWERS]


def answered(applied: Applied, reason: str, notes: tuple[ReportEntry, ...] = (), /) -> Outcome[Answer]:
    """Returns Done skipping write faults when a path was written, else write faults, else Unchanged."""
    match applied.written, applied.outcome.swap().default_value(()):
        case (_, *_), skipped:
            return Ok(Done(notes=notes, skipped=skipped))
        case (), (first, *rest):
            return Error((first, *rest))
        case _:
            return Ok(Unchanged(reason=reason))


def tallied(edits: tuple[Outcome[object], ...], notes: tuple[ReportEntry, ...] = (), /) -> Outcome[Done]:
    """Returns Done skipping faults when any item changed, else every fault."""
    return accumulated(edits).map(lambda _: Done(notes=notes)).or_else_with(lambda faults: Error(faults) if all(edit.is_error() for edit in edits) else Ok(Done(notes=notes, skipped=faults)))


# --- [DRAWING]


def confirmed[S, T: bpy.types.PropertyGroup](
    binding: Callable[[Identity], Outcome[S]],
    message: Callable[[S, bpy.types.Context, T], Outcome[tuple[str, ...]]],
    fields: tuple[str, ...],
    layout: bpy.types.UILayout,
    context: bpy.types.Context,
    properties: T,
    identity: Identity,
    /,
) -> None:
    """Draws a confirmation dialog's message lines over what the identity binds, logging their faults, then the form fields it names."""
    seq.iter(lambda line: layout.label(text=line, translate=False))(identity.telemetry.settled(binding(identity).bind(lambda bound: message(bound, context, properties))).default_value(()))
    seq.iter(lambda name: layout.prop(properties, name))(fields)


# --- [BODIES]


def documented[**P, R](run: Callable[P, R], /) -> tuple[str, str]:
    """Returns callable metadata through wrappers, partials, and bound bodies."""
    unwrapped: object = inspect.unwrap(run)
    match unwrapped:
        case partial(func=func) | BoundBody(step=func):
            return documented(func)
        case FunctionType() | MethodType() as found:
            return found.__name__, inspect.getdoc(found) or ""
        case _:
            return type(unwrapped).__name__, inspect.getdoc(unwrapped) or ""


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Answer", "Body", "BoundBody", "Call", "Command", "Done", "Empty", "Invoke", "Operator", "ReportEntry", "Unchanged", "answered", "confirmed", "tallied"]
