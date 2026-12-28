"""Extension operator declarations and Blender invocation and execution callbacks."""

from abc import abstractmethod
from collections.abc import Callable, Iterable, Mapping
from functools import partial
from pathlib import Path
from types import MappingProxyType
from typing import ClassVar, override, Protocol, TYPE_CHECKING, TypedDict, Unpack

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.addons.commands.calls import Call, documented
from rasm.addons.commands.results import Answer, Done, ReportEntry, Unchanged
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.addons.registration.forms import Callbacks, declaring, hosted_annotations, rebound
from rasm.datablocks.errors import BlenderReason, report
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.definitions import annotated
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import label

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Draw[T] = Callable[[bpy.types.UILayout, bpy.types.Context, T, Identity], None]
type Poll = classmethod[type, [bpy.types.Context], bool]


class Invoke[T: bpy.types.PropertyGroup](Protocol):
    """Invoke form deriving the operator class from its command's class, `asks` stating whether it asks for input before the body."""

    asks: ClassVar[bool]

    def classed(self, body: "Body[T]", base: type[bpy.types.Operator], /) -> Acquisitions:
        """Builds the invoked class first among the acquisitions it holds."""
        ...


class Pick(msgspec.Struct, frozen=True, kw_only=True):
    """Invocation the host defers until the pointer picks a location, showing the pending cursor."""

    asks: ClassVar[bool] = False
    cursor: "rna_enums.WindowCursorItems"

    def classed[T: bpy.types.PropertyGroup](self, body: "Body[T]", base: type[bpy.types.Operator], /) -> Acquisitions:
        """Derives the class declaring `DEPENDS_ON_CURSOR` with `bl_cursor_pending`."""
        return (body.derived(base, {"bl_options": base.bl_options | {"DEPENDS_ON_CURSOR"}, "bl_cursor_pending": self.cursor}),)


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
    named: Option[Identifier]


class Empty(bpy.types.PropertyGroup):
    """Form of operator without properties."""


class Command(msgspec.Struct, frozen=True, kw_only=True):
    """Extension operator with poll condition, button icon, native flags, undo group, and pending cursor.

    Commands of one kind and key are one host operator and equal whatever callables they hold, a registration acquiring one twice registering it once.
    """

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
        return hash((type(self), self.key))

    # --- [TEXT]

    @property
    @abstractmethod
    def key(self) -> Identifier:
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
        """Provide the classes and resources the command registers."""
        ...

    def namespace(self, name: str, /) -> dict[str, object]:
        """Derive the operator label, undo flags and polling behavior."""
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


class Operator[T: bpy.types.PropertyGroup](Command, frozen=True, kw_only=True):
    """Form group, identity-bound callbacks, body, and invoke form, keyed by the body function name unless stated."""

    form: type[T]
    run: Callable[[Call[T]], Outcome[Answer]]
    callbacks: Option[Callable[[Identity], Mapping[str, Callbacks[T]]]] = NOTHING
    invoke: Option[Invoke[T]] = NOTHING
    seed: Option[Callable[[T, bpy.types.Event, Identity], Mapping[str, Value]]] = NOTHING
    draw: Option[Draw[T]] = NOTHING
    check: Option[Callable[[bpy.types.Operator, bpy.types.Context], bool]] = NOTHING
    describe: Option[Callable[[bpy.types.Context, T], str]] = NOTHING
    primary: Option[str] = NOTHING
    named: Option[Identifier] = NOTHING

    @staticmethod
    def of[U: bpy.types.PropertyGroup](form: type[U], /, **options: Unpack[Options[U]]) -> Callable[[Callable[[Call[U]], Outcome[Answer]]], "Operator[U]"]:
        """Declare an operator from its form and command function."""
        return lambda run: Operator(form=form, run=run, **options)

    # --- [TEXT]

    @property
    @override
    def key(self) -> Identifier:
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

        def inferred() -> Option[str]:
            match tuple(name for name, definition in annotated(self.form).items() if definition.function is bpy.props.EnumProperty):
                case (name,):
                    return Some(name)
                case _:
                    return NOTHING

        return self.primary.or_else_with(inferred)

    @override
    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Builds scoped nested property groups and the operator class with hosted annotations without mutating `form`."""
        name, body = identity.name(bpy.types.Operator, self.key), Body(command=self, identity=identity)
        execute = body.execute
        form = self.callbacks.map(lambda callbacks: rebound(self.form, **callbacks(identity))).default_value(self.form)
        groups, derived_form = declaring(identity, form, MappingProxyType({}), NOTHING, scope=f"op_{self.key}")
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
        return (*groups[:-1], *self.invoke.map(lambda invoked: invoked.classed(body, base)).default_value((base,)))


class Body[T: bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Callbacks one operator class composes over its command."""

    command: Operator[T]
    identity: Identity

    @staticmethod
    def properties(operator: bpy.types.Operator, /) -> T:
        """Read the form attached to the running operator."""
        properties: T = operator.properties  # ty: ignore[invalid-assignment]
        return properties

    @staticmethod
    def derived(
        base: type[bpy.types.Operator], namespace: Mapping[str, object], /, *mixins: type, properties: Mapping[str, bpy.props._PropertyDeferred] = MappingProxyType({})
    ) -> type[bpy.types.Operator]:
        """Builds the concrete operator with its inherited RNA fields declared for Blender registration."""
        fields = {name: definition for form in (base, *reversed(mixins)) for name, definition in annotated(form).items()}
        return type(base.__name__, (*mixins, base), {**namespace, "__annotations__": {**fields, **properties}})

    # --- [CALLBACKS]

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
                    return Error(Fault.of(BlenderReason.REFUSED, operator.bl_idname, error))

            return (
                self.command.seed
                .map(seeded)
                .default_value(Ok(None))
                .bind(opened)
                .map(lambda answer: {"INTERFACE"} if answer is None else set(answer))
                .default_with(lambda faults: set(self.noted(operator, tuple(map(report, faults)), "CANCELLED")))
            )

        return invoke

    def drawing(self, drawn: Draw[T], /) -> Callable[[bpy.types.Operator, bpy.types.Context], None]:
        """Builds a host draw callback over the command's properties."""

        def draw(operator: bpy.types.Operator, context: bpy.types.Context) -> None:
            seq.iter(lambda layout: drawn(layout, context, self.properties(operator), self.identity))(option.of_optional(operator.layout).to_list())

        return draw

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
        """Run the command and report its outcome to Blender."""
        return lambda operator, context: self.finished(operator, self.performed(operator, context))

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

    def modal_finished(self, operator: bpy.types.Operator, context: bpy.types.Context, release: Callable[[Option[bpy.types.Context]], Outcome[None]], /) -> set["rna_enums.OperatorReturnItems"]:
        """Runs the command after a modal run, releasing the run kept on Done and rolled back otherwise."""
        result = self.performed(operator, context)
        match result:
            case Ok(Done() as done):
                skipped = release(NOTHING).swap().default_value(())
                return self.finished(operator, Ok(msgspec.structs.replace(done, skipped=(*done.skipped, *skipped))))
            case _:
                return self.finished(operator, combined(result, release(Some(context))).map(lambda answer, _: answer))

    # --- [REPORTS]

    @staticmethod
    def noted(operator: bpy.types.Operator, entries: Iterable[ReportEntry], outcome: "rna_enums.OperatorReturnItems", /) -> set["rna_enums.OperatorReturnItems"]:
        """Reports entries, returning outcome."""
        seq.iter(lambda entry: operator.report({entry[0]}, entry[1]))(entries)
        return {outcome}

    @staticmethod
    def reported(operator: bpy.types.Operator, result: Outcome[set["rna_enums.OperatorReturnItems"]], /) -> set["rna_enums.OperatorReturnItems"]:
        """Returns native flags and reports faults as a canceled operation."""
        return result.default_with(lambda faults: Body.noted(operator, tuple(map(report, faults)), "CANCELLED"))

    @staticmethod
    def finished(operator: bpy.types.Operator, result: Outcome[Answer], /) -> set["rna_enums.OperatorReturnItems"]:
        """Reports body result as notes and skipped faults with FINISHED, a reason with CANCELLED, or rendered faults with CANCELLED."""
        match result.merge():
            case Done(notes=notes, skipped=skipped):
                return Body.noted(operator, (*notes, *(("WARNING", text) for _, text in tuple(map(report, skipped)))), "FINISHED")
            case Unchanged(reason=reason):
                return Body.noted(operator, (("INFO", reason),), "CANCELLED")
            case tuple(faults):
                return Body.noted(operator, tuple(map(report, faults)), "CANCELLED")


# --- [OPERATIONS] -----------------------------------------------------------------------


def polled(condition: Option[Condition]) -> Mapping[str, Poll]:
    """Returns the `poll` class member testing condition, empty when absent.

    Operator states every unmet requirement through `poll_message_set`, the reason its disabled button shows.
    """

    def poll(cls: type, context: bpy.types.Context) -> bool:
        faults = condition.bind(lambda required: required.check(context).swap().to_option())
        match faults:
            case Some(failures) if issubclass(cls, bpy.types.Operator):
                cls.poll_message_set(lambda: " ".join(fault.message for fault in failures))
            case _:
                pass
        return faults.is_none()

    return condition.map(lambda _: {"poll": classmethod(poll)}).default_with(dict[str, Poll])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Body", "Command", "Draw", "Empty", "Invoke", "Operator", "Options", "Pick", "Poll", "polled"]
