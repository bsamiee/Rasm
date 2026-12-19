"""Add-on shortcuts and workspace tool maps with native event matching."""

from collections.abc import Callable, Generator, Iterator
from contextlib import contextmanager, ExitStack
from enum import auto, Enum
from functools import cache, partial
import inspect
from itertools import chain
from pathlib import Path
import runpy
import sys
from typing import Literal, Protocol, Required, runtime_checkable, TYPE_CHECKING, TypedDict

from bl_keymap_utils import keymap_hierarchy, platform_helpers
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import rna_keymap_ui

from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason

from ..data.lifecycle.acquisitions import Tier
from ..data.lifecycle.identity import Identity
from ..data.lifecycle.registration import acquired_rows, Acquisitions, Declaration
from ..data.rna.paths import rna_definition, root_in, Struct
from .native import Setting
from .placements import filled, Pairs, Placement, PopupKind, PopupTarget

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Location = tuple[str, rna_enums.SpaceTypeItems, rna_enums.RegionTypeItems]
type HierarchyNode = tuple[str, rna_enums.SpaceTypeItems, rna_enums.RegionTypeItems, list[HierarchyNode]]
type Bindings = tuple[tuple[Chord, Placement], ...]
type ModifierState = Literal[-1, 0, 1]
type Row = tuple[str, EventSpec, dict[str, list[tuple[str, Setting]]]]
type Keyconfig = list[tuple[str, dict[str, object], dict[str, list[Row]]]]


class Modifiers(TypedDict, total=False):
    """`KeyMapItems.new` keywords besides the event type and value."""

    any: bool
    shift: ModifierState
    ctrl: ModifierState
    alt: ModifierState
    oskey: ModifierState
    hyper: ModifierState
    key_modifier: "rna_enums.EventTypeItems"
    direction: "rna_enums.EventDirectionItems"
    repeat: bool
    head: bool


class EventSpec(Modifiers):
    """Binding event in the host keyconfig-data form, its type and value resolved."""

    type: "rna_enums.EventTypeItems"
    value: "rna_enums.EventValueItems"


@runtime_checkable
class Parameters(Protocol):
    """Members of the default keymap's `Params` read lazily for mouse roles and unset pie values."""

    select_mouse: "rna_enums.EventTypeItems"
    select_mouse_value: "rna_enums.EventValueItems"
    action_mouse: "rna_enums.EventTypeItems"
    tool_mouse: "rna_enums.EventTypeItems"


class Button(Enum):
    """Mouse role resolved lazily from the active keyconfig's preferences and default keymap parameters."""

    SELECT = auto()
    ACTION = auto()
    TOOL = auto()
    CONTEXT = auto()

    def event(self, parameters: Parameters, /) -> tuple["rna_enums.EventTypeItems", Option["rna_enums.EventValueItems"]]:
        """Returns the event type the role presses, with its default value when stated."""
        match self:
            case Button.SELECT:
                return parameters.select_mouse, Some(parameters.select_mouse_value)
            case Button.ACTION:
                return parameters.action_mouse, NOTHING
            case Button.TOOL:
                return parameters.tool_mouse, option.of_optional(getattr(parameters, "tool_maybe_tweak_value", None))
            case Button.CONTEXT:
                fallback = EventSpec(type=parameters.action_mouse, value="PRESS")
                event: EventSpec = getattr(parameters, "context_menu_event", fallback)
                return event["type"], Some(event["value"])


class Chord(Modifiers, total=False):
    """Binding event as `KeyMapItems.new` keywords, preserving `hyper` and deferring mouse-role lookup until needed."""

    type: Required["rna_enums.EventTypeItems | Button"]
    value: "rna_enums.EventValueItems"


# --- [SERVICES] -------------------------------------------------------------------------


class Keymap:
    """Add-on keymap items held during registration, supporting native `find_match`, `match_event`, and shortcut editors."""

    # --- [LIFECYCLE]

    def __init__(self, *, keymap: str | Location, bindings: Bindings) -> None:
        """Declares bindings by a known keymap name or an explicit name, space and region."""
        self.keymap, self.bindings = keymap, bindings
        self._items: tuple[tuple[bpy.types.KeyMap, bpy.types.KeyMapItem], ...] = ()

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Declarations each bound placement registers."""
        return acquired_rows(placement for _, placement in self.bindings)

    def acquisitions(self, identity: Identity, /) -> Outcome[Acquisitions]:
        """Adds binding items in every space of the keymap name, holding each item's removal."""

        @contextmanager
        def held(locations: tuple[Location, ...], rows: tuple[Row, ...]) -> Generator[Outcome[None]]:
            def forgotten() -> None:
                self._items = ()

            with ExitStack() as stack:
                stack.callback(forgotten)
                addons = root_in(bpy.types.WindowManager, bpy.context).bind(lambda manager: option.of_optional(manager.keyconfigs.addon)).to_list()
                keymaps = tuple(addon.keymaps.new(name, space_type=space, region_type=region) for addon in addons for name, space, region in locations)
                made = tuple(added(keymap, row, lambda item: stack.callback(keymap.keymap_items.remove, item)) for keymap in keymaps for row in rows)
                self._items = tuple(pair for pair, _ in made)
                yield accumulated(fill for _, fill in made).map(lambda _: None)

        locations = nesting(self.keymap) if isinstance(self.keymap, str) else Ok((self.keymap,))
        return combined(lambda nest, bindings: ((Tier.KEYMAP_ITEMS, held(nest, bindings)),), locations, resolved(identity, self.bindings))

    # --- [USER_ITEMS]

    def counterparts(self, context: bpy.types.Context, /) -> tuple[tuple[bpy.types.KeyMap, bpy.types.KeyMapItem], ...]:
        """Updates native keyconfigs and returns the user keymap and item matching each owned item via native `find_match`."""

        def updated(manager: bpy.types.WindowManager) -> tuple[tuple[bpy.types.KeyMap, bpy.types.KeyMapItem], ...]:
            manager.keyconfigs.update(keep_properties=True)
            return tuple(
                (keymap, item)
                for user in option.of_optional(manager.keyconfigs.user).to_list()
                for added, mine in self._items
                for keymap in option.of_optional(user.keymaps.find_match(added)).to_list()
                for item in option.of_optional(keymap.keymap_items.find_match(added, mine)).to_list()
            )

        return root_in(bpy.types.WindowManager, context).map(updated).default_value(())

    def match_event(self, context: bpy.types.Context, event: bpy.types.Event, /, *, keymap: bpy.types.KeyMap | None = None) -> Option[bpy.types.KeyMapItem]:
        """Matches the native winner in each owned map or one concrete active map."""
        active = keymap.active() if keymap is not None else None
        pairs = tuple((held, item) for held, item in self.counterparts(context) if active is None or held == active)
        owned = frozenset((keymap, item.id) for keymap, item in pairs)
        matched = (found for keymap in dict.fromkeys(keymap for keymap, _ in pairs) if (found := keymap.keymap_items.match_event(event)) is not None and (keymap, found.id) in owned)
        return option.of_optional(next(matched, None))

    # --- [DRAWING]

    def drawn(self, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws user shortcut editors, each under its user keymap."""

        def editor(row: tuple[bpy.types.KeyConfig, bpy.types.KeyMap, bpy.types.KeyMapItem]) -> None:
            user, keymap, item = row
            column = layout.column()
            column.context_pointer_set("keymap", keymap)
            rna_keymap_ui.draw_kmi([], user, keymap, item, column, 0)

        seq.iter(editor)(
            (user, keymap, item)
            for user in root_in(bpy.types.WindowManager, context).bind(lambda manager: option.of_optional(manager.keyconfigs.user)).to_list()
            for keymap, item in self.counterparts(context)
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def added(keymap: bpy.types.KeyMap, row: Row, owned: Callable[[bpy.types.KeyMapItem], object], /) -> tuple[tuple[bpy.types.KeyMap, bpy.types.KeyMapItem], Outcome[None]]:
    operator, event, properties = row
    item = keymap.keymap_items.new(operator, **event)
    owned(item)
    return (keymap, item), filled((operator, tuple(properties["properties"])), item.properties)


@contextmanager
def tool_keymap(name: str, space: "rna_enums.SpaceTypeItems", rows: tuple[Row, ...], /) -> Generator[Outcome[str | None]]:
    """Keeps a tool's uniquely named default and add-on maps until native tool registration takes ownership."""

    def removed(config: bpy.types.KeyConfig) -> None:
        seq.iter(config.keymaps.remove)(option.of_optional(config.keymaps.find(name, space_type=space, region_type="WINDOW")).to_list())

    with ExitStack() as stack:

        def made(config: bpy.types.KeyConfig) -> bpy.types.KeyMap:
            keymap = config.keymaps.new(name, space_type=space, region_type="WINDOW", tool=True)
            stack.callback(removed, config)
            return keymap

        def installed(configs: bpy.types.KeyConfigurations) -> Outcome[str | None]:
            match configs.addon:
                case bpy.types.KeyConfig() as addon:
                    others = tuple(config for config in (configs.default,) if config is not None and config != addon)
                    if any(config.keymaps.get(name) is not None for config in (*others, addon)):
                        return Error(Fault.of(Reason.UNMET, name, member="available tool keymap name"))
                    keymap = tuple(made(config) for config in (*others, addon))[-1]
                    return accumulated(outcome for _, outcome in (added(keymap, row, lambda _item: None) for row in rows)).map(lambda _: name)
                case _:
                    return Ok(None)

        configs = root_in(bpy.types.WindowManager, bpy.context).map(lambda manager: manager.keyconfigs).filter(lambda _: bool(rows))
        yield (
            configs.map(lambda held: catch(lambda: (installed(held),), exception=Exception)().map_error(partial(Fault.of, Reason.FAILED, name)).bind(lambda found: found[0])).default_value(Ok(None))
        )


def nesting(name: str, /) -> Outcome[tuple[Location, ...]]:
    """Returns distinct spaces and regions of keymap name."""

    def walked(nodes: list[HierarchyNode]) -> Iterator[Location]:
        return chain.from_iterable(chain(((label, space, region),) if label == name else (), walked(children)) for label, space, region, children in nodes)

    found = tuple(dict.fromkeys(walked(keymap_hierarchy.generate())))  # type: ignore[func-returns-value]  # ty: ignore[invalid-argument-type]
    return Ok(found).filter_with(bool, lambda _: Fault.of(Reason.ABSENT, "bl_keymap_utils.keymap_hierarchy", member=name))


@cache
def load_parameters(preset_path: str, filename: str, /) -> type:
    """Loads a bundled preset's parameter class once per session."""
    loaded = runpy.run_path(str(Path(preset_path).parent / "keymap_data" / filename))["Params"]
    match loaded:
        case type():
            return loaded
        case _:
            raise TypeError(loaded)


def parameters_for(manager: bpy.types.WindowManager, inputs: bpy.types.PreferencesInput, /) -> Outcome[Parameters]:
    """Reads bundled mouse roles from the active preset or the Blender defaults for custom presets."""

    def built(preset: str, config: bpy.types.KeyConfig) -> Parameters:
        industry = config.name == "Industry_Compatible"
        defined = load_parameters(preset, "industry_compatible_data.py" if industry else "blender_default.py")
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
            case Parameters() as params:
                return params
            case other:
                raise TypeError(other)

    def loaded(default: bpy.types.KeyConfig) -> Outcome[Parameters]:
        active = option.of_optional(manager.keyconfigs.active).filter(lambda config: config.name == "Industry_Compatible").default_value(default)
        return (
            option
            .of_optional(bpy.utils.preset_find(active.name, "keyconfig"))
            .to_result_with(partial(Fault.of, Reason.ABSENT, active.name, member="keyconfig preset"))
            .bind(lambda preset: catch(built, exception=Exception)(preset, active).map_error(partial(Fault.of, Reason.FAILED, active.name)))
        )

    return option.of_optional(manager.keyconfigs.default).to_result_with(partial(Fault.of, Reason.ABSENT, manager.keyconfigs, member="default")).bind(loaded)


def needs_default_params(bindings: Bindings, /) -> bool:
    """Whether any binding requires `blender_default.py` `Params` (a `Button` role or an unset pie value)."""
    return any(
        isinstance(chord["type"], Button) or ("value" not in chord and isinstance(placement.operator, PopupTarget) and placement.operator.kind is PopupKind.PIE) for chord, placement in bindings
    )


def resolved(identity: Identity, bindings: Bindings, /) -> Outcome[tuple[Row, ...]]:
    """Resolves bindings into keyconfig-data rows, probing `blender_default.py` lazily only when mouse roles or unset pie values require it."""

    def mac_bindings(rows: tuple[Row, ...]) -> tuple[Row, ...]:
        data: Keyconfig = [("", {}, {"items": list(rows)})]
        expanded: Keyconfig = platform_helpers.keyconfig_data_oskey_from_ctrl_for_macos(data)  # type: ignore[func-returns-value]  # ty: ignore[invalid-assignment]
        return tuple(item for _, _, block in expanded for item in block["items"])

    def row(held: Option[Parameters], chord: Chord, placement: Placement, placed: tuple[str, Pairs]) -> Row:
        pie_default: rna_enums.EventValueItems = held.map(lambda params: getattr(params, "pie_value", "PRESS")).default_value("PRESS")
        match chord["type"], held:
            case Button() as role, Some(params):
                kind, valued = role.event(params)
            case str(named), _:
                kind, valued = named, NOTHING
            case _:
                raise TypeError(chord["type"])
        pie = isinstance(placement.operator, PopupTarget) and placement.operator.kind is PopupKind.PIE
        event: EventSpec = {**chord, "type": kind, "value": chord.get("value", valued.default_value(pie_default if pie else "PRESS"))}
        operator, pairs = placed
        return operator, event, {"properties": list(pairs)}

    def parameters() -> Outcome[Option[Parameters]]:
        match bpy.context.window_manager, bpy.context.preferences:
            case bpy.types.WindowManager() as manager, bpy.types.Preferences(inputs=inputs):
                return parameters_for(manager, inputs).map(Some)
            case _:
                return Error(Fault.of(Reason.ABSENT, "bpy.context", member="window_manager"))

    held: Outcome[Option[Parameters]] = parameters() if needs_default_params(bindings) else Ok(NOTHING)
    rows = held.map(lambda params: tuple(row(params, chord, placement, placement.resolved(identity)) for chord, placement in bindings))
    return rows.map(mac_bindings) if sys.platform == "darwin" else rows


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bindings", "Button", "Chord", "Keymap", "Location", "Row", "nesting", "resolved", "tool_keymap"]
