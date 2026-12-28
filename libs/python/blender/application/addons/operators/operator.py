"""Operators declared from a function, its settings form and how they ask before running."""

from abc import abstractmethod
from collections.abc import Callable, Generator, Iterable, Mapping
from functools import partial, wraps
import inspect
import logging
from pathlib import Path
from types import FunctionType, MappingProxyType, MethodType
from typing import override, Protocol, TYPE_CHECKING, TypedDict, Unpack

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.icons import Icon, icon_declarations
from rasm.addons.operators.jobs import JOBS
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult, Report
from rasm.addons.registration.declarations import Declarations, Keyed
from rasm.addons.settings.definitions import property_definitions, PropertyCallbacks, scoped_form
from rasm.datablocks.errors import BlenderReason, report
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.records.faults import combined, Fault, Faults, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import label
from rasm.records.progress import run_steps

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Draw[T] = Callable[[bpy.types.UILayout, bpy.types.Context, T, Addon], None]
type Poll = classmethod[type, [bpy.types.Context], bool]
type Run[T: bpy.types.PropertyGroup] = Callable[[Call[T]], Outcome[OperatorResult | None] | Generator[float, None, Outcome[OperatorResult]] | None]


class Call[T: bpy.types.PropertyGroup = bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """One run of an operator: the add-on, context, settings, chosen paths and Blender's flags for the run."""

    addon: Addon
    context: bpy.types.Context
    properties: T
    paths: tuple[Path, ...] = ()
    options: bpy.types.OperatorOptions | None = None


class Invoke[T: bpy.types.PropertyGroup](Protocol):
    """Way an operator asks for input before it runs."""

    @property
    def asks(self) -> bool:
        """Whether the operator's label ends in an ellipsis, as Blender marks one that opens something first."""
        ...

    def classed(self, body: "Body[T]", base: type[bpy.types.Operator], /) -> Declarations:
        """Derive the operator class that asks, first among what it registers."""
        ...


class Options[T: bpy.types.PropertyGroup](TypedDict, total=False):
    """Fields of an operator besides its form and function."""

    key: Identifier
    label: str
    description: str
    condition: Condition | None
    callbacks: Mapping[str, PropertyCallbacks[T]] | Callable[[Addon], Mapping[str, PropertyCallbacks[T]]]
    icon: Icon | None
    options: frozenset["rna_enums.OperatorTypeFlagItems"]
    undo_group: str | None
    cursor_pending: "rna_enums.WindowCursorItems | None"
    invoke: Invoke[T] | None
    seed: Callable[[Call[T], bpy.types.Event], Mapping[str, Value]] | None
    draw: Draw[T] | None
    check: Callable[[Call[T]], bool] | None
    describe: Callable[[Call[T]], str] | None
    primary: str | None


class OperatorType(Keyed, frozen=True, kw_only=True):
    """What Blender registers for an operator or macro: its key, text, condition and flags, and the icon its buttons show.

    Two of one class and key are one operator, so an add-on that reaches one twice registers it once.
    """

    key: Identifier = ""
    label: str = ""
    description: str = ""
    condition: Condition | None = None
    icon: Icon | None = None
    options: frozenset["rna_enums.OperatorTypeFlagItems"] = frozenset({"UNDO"})
    undo_group: str | None = None
    cursor_pending: "rna_enums.WindowCursorItems | None" = None

    # --- [IDENTITY]

    def __post_init__(self) -> None:
        """Take the label from the words of the key where none is stated."""
        if not self.label:
            msgspec.structs.force_setattr(self, "label", label(self.key))

    @property
    def prerequisites(self) -> Declarations:
        """The extension's icons, where the icon is a file of it."""
        return icon_declarations(self.icon)

    def idname(self, addon: Addon, /) -> str:
        """Return the `category.name` Blender calls the operator by."""
        return addon.name(bpy.types.Operator, self.key)

    # --- [REGISTRATION]

    @abstractmethod
    def declarations(self, addon: Addon, /) -> Declarations:
        """Build the operator class and what it registers beside it."""
        ...

    def namespace(self, addon: Addon, /, *, asks: bool = False, in_steps: bool = False) -> dict[str, object]:
        """Return the class members Blender reads for text, flags and availability. A press of an operator that runs in steps changes nothing yet, and its job stores the undo step."""
        options = self.options - ({"UNDO"} if in_steps else frozenset()) | {"REGISTER"} | ({"DEPENDS_ON_CURSOR"} if self.cursor_pending is not None else frozenset())
        grouped = self.undo_group is not None or "UNDO_GROUPED" in options
        return {
            "bl_idname": self.idname(addon),
            "bl_label": f"{self.label}..." if asks else self.label,
            "bl_description": self.description,
            "bl_options": (options - {"UNDO"}) | {"UNDO_GROUPED"} if grouped else options,
            **({"bl_undo_group": self.undo_group} if self.undo_group is not None else {}),
            **({"bl_cursor_pending": self.cursor_pending} if self.cursor_pending is not None else {}),
            **polled(self.condition),
        }


class Operator[T: bpy.types.PropertyGroup = bpy.types.PropertyGroup](OperatorType, frozen=True, kw_only=True):
    """Operator running a function over an optional form of settings.

    The function's name is the key and the first paragraph of its docstring the tooltip, unless stated. `callbacks` gives named settings their items, search or update.
    `seed` fills settings nobody set when it opens, `check` redraws its popup after an edit and `describe` gives each button its tooltip, all from the `Call` the function reads.
    A function with nothing to report returns `None`, and the operator has finished. Two functions under one key are refused.

    A function that yields the share done runs in steps. A press takes the first one and goes on over the main loop, so everything the
    function reads of its call stands before its first `yield`. What it does after a share of 1 is one undo step. A script's call runs to the end.
    """

    run: Run[T]
    form: type[T] | None = None
    callbacks: Mapping[str, PropertyCallbacks[T]] | Callable[[Addon], Mapping[str, PropertyCallbacks[T]]] = MappingProxyType({})
    invoke: Invoke[T] | None = None
    seed: Callable[[Call[T], bpy.types.Event], Mapping[str, Value]] | None = None
    draw: Draw[T] | None = None
    check: Callable[[Call[T]], bool] | None = None
    describe: Callable[[Call[T]], str] | None = None
    primary: str | None = None

    @override
    def __post_init__(self) -> None:
        """Take the key and tooltip from the function where none is stated."""
        name, text = documented(self.run)
        if not self.key:
            msgspec.structs.force_setattr(self, "key", name)
        if not self.description:
            msgspec.structs.force_setattr(self, "description", " ".join(text.split("\n\n")[0].split()).removesuffix("."))
        super().__post_init__()

    @property
    @override
    def identity(self) -> object:
        """Key and the function under it, whatever is bound to that."""
        return self.key, _code(self.run)

    @staticmethod
    def of[U: bpy.types.PropertyGroup = bpy.types.PropertyGroup](form: type[U] | None = None, /, **options: Unpack[Options[U]]) -> Callable[[Run[U]], "Operator[U]"]:
        """Declare the decorated function as an operator, with a form when it has settings."""
        return lambda run: Operator(form=form, run=run, **options)

    # --- [REGISTRATION]

    @property
    def invoked(self) -> bool:
        """Whether a button invokes the operator, for its input, seeded settings or steps, in place of executing it."""
        return self.invoke is not None or self.seed is not None or self.cursor_pending is not None or self._in_steps

    @property
    def _in_steps(self) -> bool:
        return inspect.isgeneratorfunction(_unwrapped(self.run))

    @property
    def bl_property(self) -> Option[str]:
        """Setting a search popup edits and an enum button describes, the form's one enum while none is stated."""
        if self.primary is not None:
            return Some(self.primary)
        match tuple(name for name, definition in property_definitions(self.form).items() if definition.function is bpy.props.EnumProperty) if self.form is not None else ():
            case (name,):
                return Some(name)
            case _:
                return NOTHING

    @override
    def declarations(self, addon: Addon, /) -> Declarations:
        """Register the form's nested groups and the operator class, leaving the form as it was."""
        name, body, invoke = self.idname(addon), Body(definition=self, addon=addon), self.invoke
        execute = body.execute
        groups: tuple[type[bpy.types.PropertyGroup], ...] = ()
        annotations: dict[str, bpy.props._PropertyDeferred] = {}
        if self.form is not None:
            scoped, derived = scoped_form(addon, self.form, self.callbacks(addon) if callable(self.callbacks) else self.callbacks, scope=f"op_{self.key}")
            groups, annotations = scoped[:-1], property_definitions(derived)
        base: type[bpy.types.Operator] = type(
            name,
            (bpy.types.Operator,),
            {
                "__annotations__": annotations,
                "execute": execute,
                **self.namespace(addon, asks=invoke is not None and invoke.asks, in_steps=self._in_steps),
                **self.bl_property.map(lambda member: {"bl_property": member}).default_value({}),
                **({"draw": body.drawing(self.draw)} if self.draw is not None else {}),
                **({"check": body.checking(self.check)} if self.check is not None else {}),
                **({"description": body.described(self.describe)} if self.describe is not None else {}),
                **({"invoke": body.invoking(lambda operator, context, _event: Ok(execute(operator, context)))} if self.seed is not None else {}),
            },
        )
        return (*groups, *((JOBS,) if self._in_steps else ()), *(invoke.classed(body, base) if invoke is not None else (base,)))


class Body[T: bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Class members an operator class runs its definition through."""

    definition: Operator[T]
    addon: Addon

    @staticmethod
    def properties(operator: bpy.types.Operator, /) -> T:
        """Return the running operator's settings."""
        properties: T = operator.properties  # ty: ignore[invalid-assignment]
        return properties

    @staticmethod
    def derived(
        base: type[bpy.types.Operator], namespace: Mapping[str, object], /, *mixins: type, properties: Mapping[str, bpy.props._PropertyDeferred] = MappingProxyType({})
    ) -> type[bpy.types.Operator]:
        """Derive the class Blender registers, declaring its inherited properties on itself."""
        fields = {name: definition for form in (base, *reversed(mixins)) for name, definition in property_definitions(form).items()}
        return type(base.__name__, (*mixins, base), {**namespace, "__annotations__": {**fields, **properties}})

    # --- [CALLBACKS]

    def described(self, describe: Callable[[Call[T]], str], /) -> object:
        """Return the class method giving a tooltip for a button's own settings."""
        return classmethod(lambda _cls, context, properties: describe(Call(addon=self.addon, context=context, properties=properties)))

    def checking(self, check: Callable[[Call[T]], bool], /) -> Callable[[bpy.types.Operator, bpy.types.Context], bool]:
        """Return `check` over the call of a running operator."""
        return lambda operator, context: check(self.call(operator, context))

    def invoking[O: bpy.types.Operator](
        self, opening: Callable[[O, bpy.types.Context, bpy.types.Event], Outcome[Iterable[str] | None]], /
    ) -> Callable[[O, bpy.types.Context, bpy.types.Event], set[str]]:
        """Return `invoke`, which fills unset settings and then opens the input."""

        def invoke(operator: O, context: bpy.types.Context, event: bpy.types.Event) -> set[str]:
            def seeded(seed: Callable[[Call[T], bpy.types.Event], Mapping[str, Value]]) -> Outcome[None]:
                call = self.call(operator, context)
                return write(call.properties, {name: value for name, value in seed(call, event).items() if not call.properties.is_property_set(name)}).map(lambda _: None)

            def opened(_: None) -> Outcome[Iterable[str] | None]:
                try:
                    return opening(operator, context, event)
                except (RuntimeError, TypeError) as error:
                    return Error(Fault.of(BlenderReason.REFUSED, operator.bl_idname, error))

            return (
                (seeded(self.definition.seed) if self.definition.seed is not None else Ok(None))
                .bind(opened)
                .map(lambda answer: {"INTERFACE"} if answer is None else set(answer))
                .default_with(lambda faults: set(self.refused(operator, faults)))
            )

        return invoke

    def drawing(self, drawn: Draw[T], /) -> Callable[[bpy.types.Operator, bpy.types.Context], None]:
        """Return `draw` over the operator's settings."""

        def draw(operator: bpy.types.Operator, context: bpy.types.Context) -> None:
            seq.iter(lambda layout: drawn(layout, context, self.properties(operator), self.addon))(option.of_optional(operator.layout).to_list())

        return draw

    def browsing[O: bpy.types.Operator](
        self, chosen: Callable[[O, bpy.types.Context], Outcome[set["rna_enums.OperatorReturnItems"]]], /
    ) -> Callable[[O, bpy.types.Context], set["rna_enums.OperatorReturnItems"]]:
        """Return `execute` for a file browser, testing the condition again in the editor the browser returns to."""

        def execute(operator: O, context: bpy.types.Context) -> set["rna_enums.OperatorReturnItems"]:
            condition = self.definition.condition if operator.options.is_invoke else None
            available = condition.check(context) if condition is not None else Ok(None)
            return self.reported(operator, available.bind(lambda _: chosen(operator, context)))

        return execute

    @property
    def execute(self) -> Callable[[bpy.types.Operator, bpy.types.Context], set["rna_enums.OperatorReturnItems"]]:
        """`execute` of the operator class, running the function and reporting its result."""
        return lambda operator, context: self.finished(operator, self.performed(operator, context))

    # --- [EXECUTION]

    def call(self, operator: bpy.types.Operator, context: bpy.types.Context, paths: tuple[Path, ...] = (), /) -> Call[T]:
        """Return the run the function receives."""
        return Call(addon=self.addon, context=context, properties=self.properties(operator), paths=paths, options=operator.options)

    def performed(self, operator: bpy.types.Operator, context: bpy.types.Context, paths: tuple[Path, ...] = (), /) -> Outcome[OperatorResult]:
        """Run the function in the add-on's log."""

        def run() -> Outcome[OperatorResult]:
            match self.definition.run(self.call(operator, context, paths)):
                case None:
                    return Ok(Finished())
                case Generator() as steps:
                    if bpy.app.background or not operator.options.is_invoke:
                        return run_steps(steps)
                    return JOBS[self.addon].begin(steps, self.finished, title=self.definition.label, edits="UNDO" in self.definition.options)
                case answer:
                    return answer.map(lambda result: Finished() if result is None else result)

        return self.addon.log.traced(operator.bl_idname, run)

    def chose(self, operator: bpy.types.Operator, context: bpy.types.Context, paths: tuple[Path, ...], /) -> set["rna_enums.OperatorReturnItems"]:
        """Run the function over the paths chosen in a browser, refusing a choice of none."""
        return self.finished(operator, Ok(paths).filter_with(bool, lambda _: Fault.of(Reason.UNMET, self.definition.label, member="chosen file")).bind(partial(self.performed, operator, context)))

    def modal_finished(self, operator: bpy.types.Operator, context: bpy.types.Context, release: Callable[[Option[bpy.types.Context]], Outcome[None]], /) -> set["rna_enums.OperatorReturnItems"]:
        """Run the function after a modal gesture, keeping its preview when the operator finished and restoring the start otherwise."""
        result = self.performed(operator, context)
        match result:
            case Ok(Finished() as finished):
                skipped = release(NOTHING).swap().default_value(())
                return self.finished(operator, Ok(msgspec.structs.replace(finished, skipped=(*finished.skipped, *skipped))))
            case _:
                return self.finished(operator, combined(result, release(Some(context))).map(lambda answer, _: answer))

    # --- [REPORTS]

    @staticmethod
    def noted(operator: bpy.types.Operator, reports: Iterable[Report], outcome: "rna_enums.OperatorReturnItems", /) -> set["rna_enums.OperatorReturnItems"]:
        """Show the reports and return Blender's flag."""
        seq.iter(lambda entry: operator.report({entry[0]}, entry[1]))(reports)
        return {outcome}

    def refused(self, operator: bpy.types.Operator, faults: Faults, /) -> set["rna_enums.OperatorReturnItems"]:
        """Log and report the faults, and cancel."""
        self.addon.log.record(faults, level=logging.WARNING)
        return self.noted(operator, map(report, faults), "CANCELLED")

    def reported(self, operator: bpy.types.Operator, result: Outcome[set["rna_enums.OperatorReturnItems"]], /) -> set["rna_enums.OperatorReturnItems"]:
        """Return Blender's flags, or refuse with the faults."""
        return result.default_with(partial(self.refused, operator))

    def finished(self, operator: bpy.types.Operator, result: Outcome[OperatorResult], /) -> set["rna_enums.OperatorReturnItems"]:
        """Report the result, a skipped fault as a warning, and return its flag."""
        match result.merge():
            case Finished(reports=reports, skipped=skipped):
                self.addon.log.record(skipped, level=logging.WARNING)
                return self.noted(operator, (*reports, *(("WARNING", report(fault)[1]) for fault in skipped)), "FINISHED")
            case Cancelled(reason=reason):
                return self.noted(operator, (("INFO", reason),), "CANCELLED")
            case faults:
                return self.refused(operator, faults)


# --- [OPERATIONS] -----------------------------------------------------------------------


def with_service[S, T: bpy.types.PropertyGroup, R](bind: Callable[[Addon], Outcome[S]], step: Callable[[S, Call[T]], R], /) -> Callable[[Call[T]], R | Error[Faults]]:
    """Return an operator function running a step over what `bind` reads from the add-on. The step names and describes the operator."""

    @wraps(step)
    def run(call: Call[T], /) -> R | Error[Faults]:
        match bind(call.addon):
            case Ok(service):
                return step(service, call)
            case Error(faults):
                return Error(faults)

    return run


def documented(run: object, /) -> tuple[str, str]:
    """Return the name and docstring of the function under any wrappers and partials."""
    found = _unwrapped(run)
    return found.__name__ if isinstance(found, FunctionType | MethodType) else type(found).__name__, inspect.getdoc(found) or ""


def _unwrapped(run: object, /) -> object:
    match inspect.unwrap(run) if callable(run) else run:
        case partial(func=func):
            return _unwrapped(func)
        case found:
            return found


def _code(run: object, /) -> object:
    match _unwrapped(run):
        case FunctionType(__code__=code) | MethodType(__func__=FunctionType(__code__=code)):
            return code
        case found:
            return type(found)


def polled(condition: Condition | None) -> Mapping[str, Poll]:
    """Return the `poll` class member testing a condition, or no member.

    An operator lists every unmet requirement as the reason its button is disabled.
    """
    if condition is None:
        return {}

    def poll(cls: type, context: bpy.types.Context) -> bool:
        match condition.check(context):
            case Error(faults) if issubclass(cls, bpy.types.Operator):
                cls.poll_message_set(lambda: " ".join(fault.message for fault in faults))
                return False
            case answer:
                return answer.is_ok()

    return {"poll": classmethod(poll)}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Call", "Draw", "Invoke", "Operator", "OperatorType", "with_service"]
