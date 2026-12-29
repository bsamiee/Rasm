"""Operators declared from a function, its settings form and how they ask before running."""

from abc import abstractmethod
from collections.abc import Callable, Generator, Mapping
from functools import partial, wraps
import inspect
import logging
from pathlib import Path
from types import FunctionType, MappingProxyType, MethodType
from typing import Final, override, Protocol, TYPE_CHECKING, TypedDict, Unpack

import bpy
from expression import Error, Ok
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.icons import Icon, icon_declarations
from rasm.addons.operators.jobs import JOBS
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.registration.classes import native_class
from rasm.addons.registration.declarations import Declarations, Keyed
from rasm.addons.settings.definitions import is_stated, property_definitions, PropertyCallbacks, scoped_fields, subclass
from rasm.datablocks.errors import BlenderReason, report
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.records.faults import Fault, Faults, Outcome
from rasm.records.fields import Identifier
from rasm.records.names import label
from rasm.records.progress import run_steps

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Draw[T] = Callable[[bpy.types.UILayout, bpy.types.Context, T, Addon], None]
type Flags = set[rna_enums.OperatorReturnItems]
type Run[T: bpy.types.PropertyGroup] = Callable[[Call[T]], Outcome[OperatorResult | None] | Generator[float, None, Outcome[OperatorResult]] | None]


class Call[T: bpy.types.PropertyGroup = bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """One run of an operator: the add-on, context, settings, chosen paths and Blender's flags for the run."""

    addon: Addon
    context: bpy.types.Context
    properties: Final[T]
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

    @abstractmethod
    def declarations(self, addon: Addon, /) -> Declarations:
        """Build the operator class and what it registers beside it."""
        ...

    def native[B](self, base: type[B], addon: Addon, /, *, asks: bool = False, in_steps: bool = False, **members: object) -> type[B]:
        """Return the class with the text, flags and availability stated. A press of an operator that runs in steps changes nothing yet, and its job stores the undo step."""
        options = self.options - ({"UNDO"} if in_steps else frozenset()) | {"REGISTER"} | ({"DEPENDS_ON_CURSOR"} if self.cursor_pending is not None else frozenset())
        return native_class(
            base,
            self.idname(addon),
            self.condition,
            bl_label=f"{self.label}..." if asks else self.label,
            bl_description=self.description,
            bl_options=(options - {"UNDO"}) | {"UNDO_GROUPED"} if self.undo_group is not None or "UNDO_GROUPED" in options else options,
            bl_undo_group=self.undo_group,
            bl_cursor_pending=self.cursor_pending,
            **members,
        )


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
        match _unwrapped(self.run):
            case FunctionType(__code__=code) | MethodType(__func__=FunctionType(__code__=code)):
                return self.key, code
            case found:
                return self.key, type(found)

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

    @override
    def declarations(self, addon: Addon, /) -> Declarations:
        """Register the form's nested groups and the operator class, leaving the form as it was."""
        body, invoke, draw, check, describe = Body(definition=self, addon=addon), self.invoke, self.draw, self.check, self.describe
        annotations: dict[str, bpy.props._PropertyDeferred] = {}
        if self.form is not None:
            annotations = scoped_fields(addon, self.form, self.callbacks if is_stated(self.callbacks) else self.callbacks(addon), scope=f"op_{self.key}")

        enums = tuple(name for name, definition in annotations.items() if definition.function is bpy.props.EnumProperty)
        in_steps = self._in_steps

        def execute(operator: bpy.types.Operator, context: bpy.types.Context) -> Flags:
            return body.reported(operator, body.performed(operator, context))

        def drawn(operator: bpy.types.Operator, context: bpy.types.Context) -> None:
            if draw is not None and (layout := operator.layout) is not None:
                draw(layout, context, body.properties(operator), addon)

        base = self.native(
            bpy.types.Operator,
            addon,
            asks=invoke is not None and invoke.asks,
            in_steps=in_steps,
            __annotations__=annotations,
            execute=execute,
            bl_property=enums[0] if self.primary is None and len(enums) == 1 else self.primary,
            draw=None if draw is None else drawn,
            check=None if check is None else lambda operator, context: check(body.call(operator, context)),
            description=None if describe is None else classmethod(lambda _cls, context, properties: describe(Call(addon=addon, context=context, properties=properties))),
            invoke=None if self.seed is None else body.invoking(lambda operator, context, _event: Ok(execute(operator, context))),
        )
        return (*((JOBS,) if in_steps else ()), *(invoke.classed(body, base) if invoke is not None else (base,)))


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
        return subclass(base, base.__name__, {"__module__": __name__, **namespace, "__annotations__": {**fields, **properties}}, *mixins)

    # --- [CALLBACKS]

    def invoking[O: bpy.types.Operator](self, opening: Callable[[O, bpy.types.Context, bpy.types.Event], Outcome[Flags]], /) -> Callable[[O, bpy.types.Context, bpy.types.Event], Flags]:
        """Return `invoke`, which fills unset settings and then opens the input."""
        seed = self.definition.seed

        def invoke(operator: O, context: bpy.types.Context, event: bpy.types.Event) -> Flags:
            if seed is not None:
                call = self.call(operator, context)
                values = {name: value for name, value in seed(call, event).items() if not call.properties.is_property_set(name)}
                if isinstance(seeded := write(call.properties, values), Error):
                    return self.reported(operator, seeded)
            try:
                result = opening(operator, context, event)
            except (RuntimeError, TypeError) as error:
                result = Error(Fault.of(BlenderReason.REFUSED, operator.bl_idname, error))
            return self.reported(operator, result)

        return invoke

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
                    return JOBS[self.addon].begin(steps, self.reported, title=self.definition.label, edits="UNDO" in self.definition.options)
                case answer:
                    return answer.map(lambda result: Finished() if result is None else result)

        return self.addon.log.traced(operator.bl_idname, run)

    # --- [REPORTS]

    def reported(self, operator: bpy.types.Operator, result: Outcome[Flags | OperatorResult], /) -> Flags:
        """Pass through native flags or report the result, treating skipped faults as warnings and refusals as cancellations."""
        match result.merge():
            case Finished(reports=reports, skipped=skipped):
                self.addon.log.record(skipped, level=logging.WARNING)
                seq.iter(lambda entry: operator.report({entry[0]}, entry[1]))((*reports, *(("WARNING", report(fault)[1]) for fault in skipped)))
                return {"FINISHED"}
            case Cancelled(reason=reason):
                operator.report({"INFO"}, reason)
                return {"CANCELLED"}
            case set(flags):
                return flags
            case faults:
                self.addon.log.record(faults, level=logging.WARNING)
                seq.iter(lambda entry: operator.report({entry[0]}, entry[1]))(map(report, faults))
                return {"CANCELLED"}


# --- [OPERATIONS] -----------------------------------------------------------------------


def with_service[S, T: bpy.types.PropertyGroup, R](bind: Callable[[Addon], Outcome[S]], step: Callable[[S, Call[T]], R], /) -> Callable[[Call[T]], R | Error[Faults]]:
    """Return an operator function running a step over what `bind` reads from the add-on. The step names and describes the operator."""

    @wraps(step)
    def run(call: Call[T], /) -> R | Error[Faults]:
        return bind(call.addon).map(lambda service: step(service, call)).default_with(Error)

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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Call", "Draw", "Invoke", "Operator", "OperatorType", "with_service"]
