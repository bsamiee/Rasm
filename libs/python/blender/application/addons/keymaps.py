"""Shortcuts an add-on adds to Blender's keymaps, which the user edits in preferences."""

from collections.abc import Callable, Generator, Iterator
from contextlib import contextmanager, ExitStack
from enum import auto, Enum
from functools import cache, partial
import inspect
from itertools import chain, starmap
from pathlib import Path
import runpy
import sys
from typing import Literal, Protocol, Required, runtime_checkable, TYPE_CHECKING, TypedDict

from bl_keymap_utils import keymap_hierarchy, platform_helpers
import bpy
from expression import Error, Ok, Option, option
from expression.extra.result import catch
import rna_keymap_ui

from rasm.addons.addon import Addon
from rasm.addons.operators.calls import OperatorCall, PopupClass, PopupKind, PopupTarget, ResolvedCall
from rasm.addons.operators.operator import OperatorType
from rasm.addons.registration.classes import Interface
from rasm.addons.registration.declarations import Declarations, declared_by
from rasm.datablocks.operators import OperatorFunction, OperatorValue
from rasm.datablocks.rna.structs import BpyStruct, context_member, rna_definition
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Location = tuple[str, rna_enums.SpaceTypeItems, rna_enums.RegionTypeItems]
type _HierarchyNode = tuple[str, rna_enums.SpaceTypeItems, rna_enums.RegionTypeItems, list[_HierarchyNode]]
type _ModifierState = Literal[-1, 0, 1]


@runtime_checkable
class _Parameters(Protocol):
    """Members of the default keymap's `Params` read lazily for mouse roles and unset pie values."""

    select_mouse: "rna_enums.EventTypeItems"
    select_mouse_value: "rna_enums.EventValueItems"
    action_mouse: "rna_enums.EventTypeItems"
    tool_mouse: "rna_enums.EventTypeItems"


class _Modifiers(TypedDict, total=False):
    """`KeyMapItems.new` keywords besides the event type and value."""

    any: bool
    shift: _ModifierState
    ctrl: _ModifierState
    alt: _ModifierState
    oskey: _ModifierState
    hyper: _ModifierState
    key_modifier: "rna_enums.EventTypeItems"
    direction: "rna_enums.EventDirectionItems"
    repeat: bool
    head: bool


class _EventSpec(_Modifiers):
    """Binding event in the host keyconfig-data form, its type and value resolved."""

    type: "rna_enums.EventTypeItems"
    value: "rna_enums.EventValueItems"


type Row = tuple[str, _EventSpec, dict[str, list[tuple[str, OperatorValue]]]]
type _Keyconfig = list[tuple[str, dict[str, object], dict[str, list[Row]]]]


class MouseButton(Enum):
    """Mouse button by its role in the user's keymap, which left or right click select decides."""

    SELECT = auto()
    ACTION = auto()
    TOOL = auto()
    CONTEXT = auto()

    def event(self, parameters: _Parameters, /) -> tuple["rna_enums.EventTypeItems", "rna_enums.EventValueItems | None"]:
        """Returns the event type the role presses, with its default value when stated."""
        match self:
            case MouseButton.SELECT:
                return parameters.select_mouse, parameters.select_mouse_value
            case MouseButton.ACTION:
                return parameters.action_mouse, None
            case MouseButton.TOOL:
                return parameters.tool_mouse, getattr(parameters, "tool_maybe_tweak_value", None)
            case MouseButton.CONTEXT:
                fallback = _EventSpec(type=parameters.action_mouse, value="PRESS")
                event: _EventSpec = getattr(parameters, "context_menu_event", fallback)
                return event["type"], event["value"]


class Chord(_Modifiers, total=False):
    """Key or mouse button with its modifiers, as `KeyMapItems.new` takes them."""

    type: Required["rna_enums.EventTypeItems | MouseButton"]
    value: "rna_enums.EventValueItems"


type Bindings = tuple[tuple[Chord, OperatorCall | OperatorType | OperatorFunction | PopupClass | PopupTarget], ...]


class Keymap:
    """Shortcuts in one of Blender's keymaps, each calling an operator or opening a popup.

    `name` is the keymap as Blender's preferences list it, in every editor holding one of that name, or the name with one space and region.
    """

    def __init__(self, name: str | Location, bindings: Bindings, /) -> None:
        """Bind operators in a named keymap."""
        self.name, self.bindings = name, bindings
        self._items: dict[Addon, tuple[tuple[bpy.types.KeyMap, bpy.types.KeyMapItem], ...]] = {}

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> Declarations:
        """The bound operators and popups the add-on declares."""
        return declared_by(OperatorCall.of(target) for _, target in self.bindings)

    def declarations(self, addon: Addon, /) -> Outcome[Declarations]:
        """Add an item per binding to the add-on keymap of every editor the name matches."""

        @contextmanager
        def held(locations: tuple[Location, ...], rows: tuple[Row, ...]) -> Generator[Outcome[None]]:
            with ExitStack() as stack:
                stack.callback(self._items.pop, addon, None)
                made = accumulated(
                    _added(keymap, row, stack)
                    for config in _configuration(bpy.context, lambda configs: configs.addon).to_list()
                    for name, space, region in locations
                    for keymap in (config.keymaps.new(name, space_type=space, region_type=region),)
                    for row in rows
                )
                yield made.map(lambda items: self._items.update({addon: items}))

        locations = nesting(self.name) if isinstance(self.name, str) else Ok((self.name,))
        return combined(locations, resolved(addon, self.bindings)).map(lambda nest, rows: (Interface(partial(held, nest, rows)),))

    # --- [USER_ITEMS]

    def counterparts(self, context: bpy.types.Context, /) -> tuple[tuple[bpy.types.KeyMap, bpy.types.KeyMapItem], ...]:
        """Updates native keyconfigs and returns the user keymap and item matching each owned item via native `find_match`."""

        def updated(manager: bpy.types.WindowManager) -> tuple[tuple[bpy.types.KeyMap, bpy.types.KeyMapItem], ...]:
            manager.keyconfigs.update(keep_properties=True)
            return tuple(
                (keymap, item)
                for user in option.of_optional(manager.keyconfigs.user).to_list()
                for original, mine in chain.from_iterable(self._items.values())
                if (keymap := user.keymaps.find_match(original)) is not None and (item := keymap.keymap_items.find_match(original, mine)) is not None
            )

        return context_member(context, bpy.types.WindowManager).to_option().map(updated).default_value(())

    def match_event(self, context: bpy.types.Context, event: bpy.types.Event, /, *, keymap: bpy.types.KeyMap | None = None) -> Option[bpy.types.KeyMapItem]:
        """Matches the native winner in each owned map or one concrete active map."""
        active = keymap.active() if keymap is not None else None
        pairs = tuple((held, item.id) for held, item in self.counterparts(context) if active is None or held == active)
        owned = frozenset(pairs)
        return option.of_optional(
            next((found for held in dict.fromkeys(keymap for keymap, _ in pairs) if (found := held.keymap_items.match_event(event)) is not None and (held, found.id) in owned), None)
        )

    # --- [DRAWING]

    def editors(self, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, _addon: Addon) -> None:
        """Draws the user's shortcuts with Blender's fields for changing them, as an item of a layout."""
        for user in _configuration(context, lambda configs: configs.user).to_list():
            for keymap, item in self.counterparts(context):
                column = layout.column()
                column.context_pointer_set("keymap", keymap)
                rna_keymap_ui.draw_kmi([], user, keymap, item, column, 0)

    def hints(self, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, _addon: Addon) -> None:
        """Draws the keys of the user's shortcuts, as an item of a layout."""
        for _, item in self.counterparts(context):
            layout.template_event_from_keymap_item(item, text=item.name, translate=False)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _configuration(context: bpy.types.Context, select: Callable[[bpy.types.KeyConfigurations], bpy.types.KeyConfig | None], /) -> Option[bpy.types.KeyConfig]:
    return context_member(context, bpy.types.WindowManager).to_option().bind(lambda manager: option.of_optional(select(manager.keyconfigs)))


@contextmanager
def tool_keymap(name: str, space: "rna_enums.SpaceTypeItems", rows: tuple[Row, ...], /) -> Generator[Outcome[str | None]]:
    """Keeps a tool's uniquely named default and add-on maps until native tool registration takes ownership."""
    with ExitStack() as stack:

        def made(config: bpy.types.KeyConfig) -> bpy.types.KeyMap:
            keymap = config.keymaps.new(name, space_type=space, region_type="WINDOW", tool=True)

            def remove() -> None:
                if config.keymaps.find(name, space_type=space, region_type="WINDOW") == keymap:
                    config.keymaps.remove(keymap)

            stack.callback(remove)
            return keymap

        def installed(configs: bpy.types.KeyConfigurations) -> Outcome[str | None]:
            match configs.addon:
                case bpy.types.KeyConfig() as addon if rows:
                    configs_used = tuple(dict.fromkeys(config for config in (configs.default, addon) if config is not None))
                    if any(config.keymaps.get(name) is not None for config in configs_used):
                        return Error(Fault.of(Reason.UNMET, name, member="available tool keymap name"))
                    keymap = tuple(map(made, configs_used))[-1]
                    return accumulated(_added(keymap, row) for row in rows).map(lambda _: name)
                case _:
                    return Ok(None)

        try:
            result = context_member(bpy.context, bpy.types.WindowManager).to_option().map(lambda manager: installed(manager.keyconfigs)).default_value(Ok(None))
        except (RuntimeError, TypeError) as error:
            result = Error(Fault.of(Reason.FAILED, name, error))
        yield result


def _added(keymap: bpy.types.KeyMap, row: Row, /, owned: ExitStack | None = None) -> Outcome[tuple[bpy.types.KeyMap, bpy.types.KeyMapItem]]:
    operator, event, properties = row
    item = keymap.keymap_items.new(operator, **event)
    if owned is not None:
        owned.callback(keymap.keymap_items.remove, item)
    return ResolvedCall(operator, tuple(properties["properties"])).written(item.properties).map(lambda _: (keymap, item))


def nesting(name: str, /) -> Outcome[tuple[Location, ...]]:
    """Returns distinct spaces and regions of keymap name."""

    def walked(nodes: list[_HierarchyNode]) -> Iterator[Location]:
        return chain.from_iterable(chain(((label, space, region),) if label == name else (), walked(children)) for label, space, region, children in nodes)

    found = tuple(dict.fromkeys(walked(keymap_hierarchy.generate())))  # type: ignore[func-returns-value]  # ty: ignore[invalid-argument-type]
    return Ok(found).filter_with(bool, lambda _: Fault.of(Reason.ABSENT, "bl_keymap_utils.keymap_hierarchy", member=name))


def resolved(addon: Addon, bindings: Bindings, /) -> Outcome[tuple[Row, ...]]:
    """Resolves bindings into keyconfig-data rows, probing `blender_default.py` lazily only when mouse roles or unset pie values require it."""

    def mac_bindings(rows: list[Row]) -> tuple[Row, ...]:
        data: _Keyconfig = [("", {}, {"items": rows})]
        expanded: _Keyconfig = platform_helpers.keyconfig_data_oskey_from_ctrl_for_macos(data)  # type: ignore[func-returns-value]  # ty: ignore[invalid-assignment]
        return tuple(item for _, _, block in expanded for item in block["items"])

    def rows(params: _Parameters | None) -> tuple[Row, ...]:
        def row(chord: Chord, call: OperatorCall) -> Row:
            match chord["type"], params:
                case MouseButton() as role, selected if selected is not None:
                    kind, valued = role.event(selected)
                case str(named), _:
                    kind, valued = named, None
                case _:
                    raise TypeError(chord["type"])
            fallback = getattr(params, "pie_value", "PRESS") if pie(call) else "PRESS"
            event: _EventSpec = {**chord, "type": kind, "value": chord.get("value", valued or fallback)}
            target = call.resolved(addon)
            return target.idname, event, {"properties": list(target.pairs)}

        bindings_data = list(starmap(row, calls))
        return mac_bindings(bindings_data) if sys.platform == "darwin" else tuple(bindings_data)

    def pie(call: OperatorCall) -> bool:
        return isinstance(call.operator, PopupClass | PopupTarget) and call.operator.kind is PopupKind.PIE

    calls = tuple((chord, OperatorCall.of(target)) for chord, target in bindings)
    requires_roles = any(isinstance(chord["type"], MouseButton) or ("value" not in chord and pie(call)) for chord, call in calls)
    match requires_roles, bpy.context.window_manager, bpy.context.preferences:
        case False, _, _:
            return Ok(rows(None))
        case True, bpy.types.WindowManager() as manager, bpy.types.Preferences(inputs=inputs):
            return _parameters_for(manager, inputs).map(rows)
        case _:
            return Error(Fault.of(Reason.ABSENT, "bpy.context", member="window_manager"))


def _parameters_for(manager: bpy.types.WindowManager, inputs: bpy.types.PreferencesInput, /) -> Outcome[_Parameters]:
    """Reads bundled mouse roles from the active preset or the Blender defaults for custom presets."""

    def built(preset: str, config: bpy.types.KeyConfig) -> _Parameters:
        industry = config.name == "Industry_Compatible"
        defined = _load_parameters(preset, "industry_compatible_data.py" if industry else "blender_default.py")
        stated: dict[str, object] = {prop.identifier: getattr(held, prop.identifier) for held in option.of_optional(config.preferences).to_list() for prop in rna_definition(held).properties}
        emulated = inputs.use_mouse_emulate_3_button and inputs.mouse_emulate_3_button_modifier == "ALT"
        alternate = bool(stated.get("use_alt_tool" if stated.get("select_mouse") == "LEFT" else "use_alt_cursor"))
        settings = (
            {"use_mouse_emulate_3_button": inputs.use_mouse_emulate_3_button}
            if industry
            else {
                **{name: stated[name] for name in inspect.signature(defined).parameters if name in stated},
                "use_mouse_emulate_3_button": emulated,
                "use_alt_tool_or_cursor": not emulated and alternate,
            }
        )
        match defined(**settings):
            case _Parameters() as params:
                return params
            case other:
                raise TypeError(other)

    def loaded(default: bpy.types.KeyConfig) -> Outcome[_Parameters]:
        active = option.of_optional(manager.keyconfigs.active).filter(lambda config: config.name == "Industry_Compatible").default_value(default)
        return (
            option
            .of_optional(bpy.utils.preset_find(active.name, "keyconfig"))
            .to_result_with(partial(Fault.of, Reason.ABSENT, active.name, member="keyconfig preset"))
            .bind(lambda preset: catch(built, exception=Exception)(preset, active).map_error(partial(Fault.of, Reason.FAILED, active.name)))
        )

    return option.of_optional(manager.keyconfigs.default).to_result_with(partial(Fault.of, Reason.ABSENT, manager.keyconfigs, member="default")).bind(loaded)


@cache
def _load_parameters(preset_path: str, filename: str, /) -> type:
    """Loads a bundled preset's parameter class once per session."""
    loaded = runpy.run_path(str(Path(preset_path).parent / "keymap_data" / filename))["Params"]
    match loaded:
        case type():
            return loaded
        case _:
            raise TypeError(loaded)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Chord", "Keymap", "MouseButton"]
