"""Extension commands, operator and macro classes, typed operator invocation, runtime options, and popup targets."""

from abc import abstractmethod
from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager, nullcontext
from enum import Enum
from functools import partial
import inspect
from pathlib import Path
from types import FunctionType, MappingProxyType, MethodType
from typing import ClassVar, override, Protocol, Self, TYPE_CHECKING, TypedDict, Unpack

import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, option, Some, try_downcast
from expression.collections import seq
import msgspec

from rasm.records import accumulated, Fault, label, Outcome, Reason

from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import acquired_rows, Acquisitions, Declaration, Tier
from ..data.rna.conditions import Condition, polled
from ..data.rna.descriptors import Scalar, Value
from ..data.rna.paths import rna, rna_definition, RnaPath, Struct
from ..data.rna.properties import annotated, Callbacks, declaring, hosted_annotations, rebound
from ..data.rna.snapshots import Applied, assigned
from ..errors import rendered

if TYPE_CHECKING:
    import _bpy_types
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Operation = Callable[[rna_enums.OperatorContextItems, bool], set[rna_enums.OperatorReturnItems]]
type Setting = Scalar | tuple[Scalar, ...]
type Pairs = tuple[tuple[str, Setting], ...]
type Draw[T] = Callable[[bpy.types.UILayout, bpy.types.Context, T, Identity], None]
type Answer = Done | Unchanged
type ReportEntry = tuple[rna_enums.WmReportItems, str]


class PopupKind(Enum):
    """Registered popup kind with its host base, window manager call operator, and layout button."""

    MENU = (bpy.types.Menu, bpy.ops.wm.call_menu, "menu")
    PIE = (bpy.types.Menu, bpy.ops.wm.call_menu_pie, None)
    PANEL = (bpy.types.Panel, bpy.ops.wm.call_panel, "popover")
    SHELF = (bpy.types.AssetShelf, bpy.ops.wm.call_asset_shelf_popover, "template_asset_shelf_popover")

    def __init__(self, base: type[Struct], operator: Operation, button: str | None) -> None:
        """Holds the host base, the call operator, and the `UILayout` function the button draws through."""
        self.base, self.operator = base, operator
        self.button: Option[bpy.types.Function] = option.of_optional(button).map(rna_definition(bpy.types.UILayout).functions.__getitem__)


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


class RuntimeOptions(msgspec.Struct, frozen=True, kw_only=True):
    """Snapshot of Blender 5.4 `Operator.options` runtime flags for an operator invocation."""

    is_grab_cursor: bool = False
    is_invoke: bool = False
    is_repeat: bool = False
    is_repeat_last: bool = False
    use_cursor_region: bool = False

    @classmethod
    def of(cls, options: bpy.types.OperatorOptions, /) -> Self:
        """Copies runtime flags from a live `bpy.types.OperatorOptions` instance."""
        return cls(is_grab_cursor=options.is_grab_cursor, is_invoke=options.is_invoke, is_repeat=options.is_repeat, is_repeat_last=options.is_repeat_last, use_cursor_region=options.use_cursor_region)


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
        return {
            "bl_idname": name,
            "bl_label": f"{self.title}..." if self.asks else self.title,
            "bl_description": self.description,
            "bl_options": self.options | {"REGISTER"},
            **self.undo_group.map(lambda group: {"bl_undo_group": group}).default_with(dict[str, str]),
            **self.cursor_pending.map(lambda cursor: {"bl_cursor_pending": cursor}).default_with(dict[str, str]),
            **polled(self.condition),
        }


class PopupTarget(msgspec.Struct, frozen=True):
    """Registered menu, panel, or asset shelf by class or extension key, opened as its kind."""

    target: "type[bpy.types.Menu | bpy.types.Panel | bpy.types.AssetShelf | _bpy_types.Menu | _bpy_types.Panel | _bpy_types.AssetShelf] | Key"
    kind: PopupKind


class Placement(msgspec.Struct, frozen=True):
    """Operator with property values in the host keymap-data form."""

    operator: Command | Operation | PopupTarget
    values: Mapping[str, Setting] = MappingProxyType({})

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Declarations the placed operator registers."""
        return acquired_rows((self.operator,))

    @classmethod
    def context(cls, operator: Operation, path: RnaPath, /, **values: Setting) -> Self:
        """Places a stock `wm.context_*` operator over a context path with its other property values."""
        return cls(operator, MappingProxyType({"data_path": rna(path), **values}))

    def resolved(self, identity: Identity, /) -> tuple[str, Pairs]:
        """Resolves operator idname and property pairs, an opened popup's name leading its call operator's values."""
        values = tuple(self.values.items())
        match self.operator:
            case PopupTarget(kind=kind) as opened:
                return _dotted(kind.operator), (("name", idname(identity, opened)), *values)
            case operator:
                return idname(identity, operator), values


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
    options: RuntimeOptions = RuntimeOptions()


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
        return self.named.default_with(lambda: _documented(self.run)[0])

    @property
    @override
    def description(self) -> str:
        """First paragraph of the body docstring."""
        return " ".join(_documented(self.run)[1].split("\n\n")[0].split()).removesuffix(".")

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
        form = self.callbacks.map(lambda callbacks: rebound(self.form, **callbacks(identity))).default_value(self.form)
        nested_groups, derived_form = declaring(identity, form, MappingProxyType({}), NOTHING, scope=self.key)
        nested_only = nested_groups[:-1]
        base: type[bpy.types.Operator] = type(
            name,
            (bpy.types.Operator,),
            {
                "__annotations__": hosted_annotations(derived_form),
                "execute": body.execute,
                **self.namespace(name),
                **self.bl_property.map(lambda member: {"bl_property": member}).default_value({}),
                **self.draw.map(lambda _: {"draw": body.draw}).default_value({}),
                **self.check.map(lambda callback: {"check": callback}).default_value({}),
                **self.describe.map(lambda describe: {"description": classmethod(lambda _cls, context, properties: describe(context, properties))}).default_value({}),
                **self.seed.map(lambda _: {"invoke": body.invoking(lambda operator, context, _event: Ok(body.execute(operator, context)))}).default_value({}),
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

    def derived(self, base: type[bpy.types.Operator], namespace: Mapping[str, object], /, *mixins: type) -> type:
        """Builds the concrete operator with its inherited RNA fields declared for Blender registration."""
        fields = {name: definition for form in (base, *reversed(mixins)) for name, definition in annotated(form).items()}
        primary = self.command.bl_property.map(lambda member: {"bl_property": member}).default_value({})
        return type(base.__name__, (*mixins, base), {"__annotations__": fields, **primary, **namespace})

    # --- [REPORTS]

    @staticmethod
    def noted(operator: bpy.types.Operator, entries: Iterable[ReportEntry], outcome: "rna_enums.OperatorReturnItems", /) -> set["rna_enums.OperatorReturnItems"]:
        """Reports entries, returning outcome."""
        seq.iter(lambda entry: operator.report({entry[0]}, entry[1]))(entries)
        return {outcome}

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

    def performed(self, operator: bpy.types.Operator, context: bpy.types.Context, paths: tuple[Path, ...] = (), /) -> Outcome[Answer]:
        """Runs the command over operator properties, chosen paths, and runtime options inside one telemetry span."""
        return self.identity.telemetry.spanned(
            operator.bl_idname, lambda: self.command.run(Call(identity=self.identity, context=context, properties=self.properties(operator), paths=paths, options=RuntimeOptions.of(operator.options)))
        )

    def chose(self, operator: bpy.types.Operator, context: bpy.types.Context, paths: tuple[Path, ...], /) -> set["rna_enums.OperatorReturnItems"]:
        """Runs the command over the paths a browser chose and reports its result, unmet fault when no path was chosen."""
        return self.finished(operator, Ok(paths).filter_with(bool, lambda _: Fault.of(Reason.UNMET, self.command.title, member="chosen file")).bind(partial(self.performed, operator, context)))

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
                return self.finished(operator, Ok(release(NOTHING).map(lambda _: done).default_with(lambda faults: msgspec.structs.replace(done, skipped=(*done.skipped, *faults)))))
            case Unchanged() as unchanged:
                return self.finished(operator, release(Some(context)).map(lambda _: unchanged))
            case tuple(faults):
                return self.noted(operator, (*rendered(faults), *release(Some(context)).map(lambda _: ()).default_with(rendered)), "CANCELLED")

    # --- [DRAWING]

    @property
    def draw(self) -> Callable[[bpy.types.Operator, bpy.types.Context], None]:
        """Class `draw` laying out the command's draw over the operator properties."""

        def draw(operator: bpy.types.Operator, context: bpy.types.Context) -> None:
            seq.iter(lambda layout: seq.iter(lambda drawn: drawn(layout, context, self.properties(operator), self.identity))(self.command.draw.to_list()))(
                option.of_optional(operator.layout).to_list()
            )

        return draw

    # --- [INVOCATION]

    def invoking[O: bpy.types.Operator](
        self, opening: Callable[[O, bpy.types.Context, bpy.types.Event], Outcome[set["rna_enums.OperatorReturnItems"]]], /
    ) -> Callable[[O, bpy.types.Context, bpy.types.Event], set["rna_enums.OperatorReturnItems"]]:
        """Returns invoke writing seed values into unset properties, then opening the form."""

        def invoke(operator: O, context: bpy.types.Context, event: bpy.types.Event) -> set["rna_enums.OperatorReturnItems"]:
            return (
                self.command.seed
                .map(
                    lambda seed: assigned(
                        operator.properties, {(name,): value for name, value in seed(self.properties(operator), event, self.identity).items() if not operator.properties.is_property_set(name)}
                    )
                )
                .default_value(Ok(None))
                .bind(lambda _: opening(operator, context, event))
                .default_with(lambda faults: self.noted(operator, rendered(faults), "CANCELLED"))
            )

        return invoke


class Macro(Command, frozen=True, kw_only=True):
    """Operator steps run in one undo step and redo entry, stating the key and description no body function holds."""

    key: Key = msgspec.field()
    description: str = msgspec.field()
    steps: tuple[Placement, *tuple[Placement, ...]]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Declarations the macro's steps register."""
        return acquired_rows(self.steps)

    @override
    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Builds macro class, defining its steps after class registration."""
        name = identity.name(bpy.types.Operator, self.key)
        kind: type[bpy.types.Macro] = type(name, (bpy.types.Macro,), self.namespace(name))

        @contextmanager
        def defined() -> Generator[Outcome[None]]:
            yield accumulated(filled(placed, kind.define(placed[0]).properties) for step in self.steps for placed in (step.resolved(identity),)).map(lambda _: None)

        return kind, (Tier.OPERATORS, defined())


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CALLS]


def idname(identity: Identity, target: Command | Operation | PopupTarget, /) -> str:
    """Resolves an extension key under its host name form, a class's RNA identifier, or a stock operator's `bpy.ops` path."""
    match target:
        case PopupTarget(target=str(key), kind=kind):
            return identity.name(kind.base, key)
        case PopupTarget(target=type() as opened) if issubclass(opened, bpy.types.bpy_struct):
            return rna_definition(opened).identifier
        case PopupTarget():
            raise TypeError(target)
        case Command() as command:
            return identity.name(bpy.types.Operator, command.key)
        case _:
            return _dotted(target)


def filled(placed: tuple[str, Pairs], properties: object, /) -> Outcome[None]:
    """Writes placed pairs onto the operator properties of a button, keymap item, gizmo, or macro step."""
    operator, pairs = placed
    return (
        option
        .of_optional(try_downcast(bpy.types.OperatorProperties, properties))
        .to_result_with(lambda: Fault.of(Reason.ABSENT, operator, member="properties"))
        .bind(lambda held: assigned(held, {(name,): value for name, value in pairs}))
    )


def called(
    operator: Operation | str,
    properties: Mapping[str, Setting | set[str] | Option[Setting]],
    /,
    *,
    context: "rna_enums.OperatorContextItems" = "EXEC_DEFAULT",
    undo: bool = False,
    override: Option[bpy.types.ContextTempOverride] = NOTHING,
) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
    """Calls a `bpy.ops` operator handle or `category.name` `bl_idname`, leaving Nothing-valued properties unset."""
    keywords = {key: value for key, held in properties.items() for value in (held.to_list() if isinstance(held, Some | Nothing) else (held,))}
    match _resolved_operator(operator):
        case Error(faults):
            return Error(faults)
        case Ok((identifier, target)):
            pass
    request = f"bpy.ops.{identifier}({', '.join(f'{key}={value!r}' for key, value in keywords.items())})"
    try:
        with override.default_with(nullcontext):
            answered_set: frozenset[rna_enums.OperatorReturnItems] = frozenset(target(context, undo, **keywords))
    except AttributeError as error:
        return Error(Fault.of(Reason.ABSENT, "bpy.ops", error, member=identifier))
    except (RuntimeError, TypeError) as error:
        return Error(Fault.of(Reason.FAILED, request, error))
    return Ok(answered_set).filter_with(lambda answer: not answer.isdisjoint(("FINISHED", "RUNNING_MODAL", "INTERFACE")), lambda answer: Fault.of(Reason.FAILED, request, ", ".join(sorted(answer))))


def _resolved_operator(operator: Operation | str, /) -> Outcome[tuple[str, Operation]]:
    """Resolves either a `category.name` `bl_idname` string or a live `bpy.ops` callable handle."""
    match operator:
        case str(bl_idname):
            match bl_idname.split(".", 1):
                case [category, name] if category and name:
                    try:
                        resolved: Operation = getattr(getattr(bpy.ops, category), name)
                    except AttributeError as error:
                        return Error(Fault.of(Reason.ABSENT, "bpy.ops", error, member=bl_idname))
                    return Ok((bl_idname, resolved))
                case _:
                    return Error(Fault.of(Reason.INVALID, bl_idname, "expected 'category.name' bl_idname"))
        case handle:
            return Ok((_dotted(handle), handle))


def _dotted(operator: Operation, /) -> str:
    """Returns the `category.name` Python identifier of a `bpy.ops` operator handle."""
    method = getattr(operator, "idname_py", None)
    if callable(method):
        return str(method())
    module_tail = getattr(operator, "__module__", "").removeprefix("bpy.ops.")
    op_name = getattr(operator, "__name__", "")
    return f"{module_tail}.{op_name}" if module_tail and op_name else op_name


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


def _documented[**P, R](run: Callable[P, R], /) -> tuple[str, str]:
    """Returns callable metadata through wrappers, partials, and bound bodies."""
    unwrapped: object = inspect.unwrap(run)
    match unwrapped:
        case partial(func=func) | BoundBody(step=func):
            return _documented(func)
        case FunctionType() | MethodType() as found:
            return found.__name__, inspect.getdoc(found) or ""
        case _:
            return type(unwrapped).__name__, inspect.getdoc(unwrapped) or ""


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Answer",
    "Body",
    "BoundBody",
    "Call",
    "Command",
    "Done",
    "Draw",
    "Empty",
    "Invoke",
    "Macro",
    "Operation",
    "Operator",
    "Options",
    "Pairs",
    "Placement",
    "PopupKind",
    "PopupTarget",
    "ReportEntry",
    "RuntimeOptions",
    "Setting",
    "Unchanged",
    "answered",
    "called",
    "confirmed",
    "filled",
    "idname",
    "tallied",
]
