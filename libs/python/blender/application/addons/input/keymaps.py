"""Add-on shortcuts and workspace tool maps with native event matching."""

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
from expression.collections import seq
from expression.extra.result import catch
import rna_keymap_ui

from rasm.addons.commands.placements import filled, Placement, PopupKind, PopupTarget
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Tier
from rasm.addons.registration.declarations import acquired_rows, Acquisitions, Declaration
from rasm.datablocks.operators import Setting
from rasm.datablocks.rna.paths import rna_definition, root_in, Struct
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Location = tuple[str, rna_enums.SpaceTypeItems, rna_enums.RegionTypeItems]
type _HierarchyNode = tuple[str, rna_enums.SpaceTypeItems, rna_enums.RegionTypeItems, list[_HierarchyNode]]
type Bindings = tuple[tuple[Chord, Placement], ...]
type _ModifierState = Literal[-1, 0, 1]
type Row = tuple[str, _EventSpec, dict[str, list[tuple[str, Setting]]]]
type _Keyconfig = list[tuple[str, dict[str, object], dict[str, list[Row]]]]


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


@runtime_checkable
class _Parameters(Protocol):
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

    def event(self, parameters: _Parameters, /) -> tuple["rna_enums.EventTypeItems", "rna_enums.EventValueItems | None"]:
        """Returns the event type the role presses, with its default value when stated."""
        match self:
            case Button.SELECT:
                return parameters.select_mouse, parameters.select_mouse_value
            case Button.ACTION:
                return parameters.action_mouse, None
            case Button.TOOL:
                return parameters.tool_mouse, getattr(parameters, "tool_maybe_tweak_value", None)
            case Button.CONTEXT:
                fallback = _EventSpec(type=parameters.action_mouse, value="PRESS")
                event: _EventSpec = getattr(parameters, "context_menu_event", fallback)
                return event["type"], event["value"]


class Chord(_Modifiers, total=False):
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
            with ExitStack() as stack:
                stack.callback(setattr, self, "_items", ())
                made = tuple(
                    ((keymap, item), outcome)
                    for addon in _configuration(bpy.context, lambda configs: configs.addon).to_list()
                    for name, space, region in locations
                    for keymap in (addon.keymaps.new(name, space_type=space, region_type=region),)
                    for row in rows
                    for item, outcome in (_added(keymap, row, stack),)
                )
                self._items = tuple(pair for pair, _ in made)
                yield accumulated(outcome for _, outcome in made).map(lambda _: None)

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
                for original, mine in self._items
                if (keymap := user.keymaps.find_match(original)) is not None and (item := keymap.keymap_items.find_match(original, mine)) is not None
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

        seq.iter(editor)((user, keymap, item) for user in _configuration(context, lambda configs: configs.user).to_list() for keymap, item in self.counterparts(context))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _configuration(context: bpy.types.Context, select: Callable[[bpy.types.KeyConfigurations], bpy.types.KeyConfig | None], /) -> Option[bpy.types.KeyConfig]:
    return root_in(bpy.types.WindowManager, context).bind(lambda manager: option.of_optional(select(manager.keyconfigs)))


def _added(keymap: bpy.types.KeyMap, row: Row, /, owned: ExitStack | None = None) -> tuple[bpy.types.KeyMapItem, Outcome[None]]:
    operator, event, properties = row
    item = keymap.keymap_items.new(operator, **event)
    if owned is not None:
        owned.callback(keymap.keymap_items.remove, item)
    return item, filled((operator, tuple(properties["properties"])), item.properties)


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
                    return accumulated(_added(keymap, row)[1] for row in rows).map(lambda _: name)
                case _:
                    return Ok(None)

        try:
            result = root_in(bpy.types.WindowManager, bpy.context).map(lambda manager: installed(manager.keyconfigs)).default_value(Ok(None))
        except (RuntimeError, TypeError) as error:
            result = Error(Fault.of(Reason.FAILED, name, error))
        yield result


def nesting(name: str, /) -> Outcome[tuple[Location, ...]]:
    """Returns distinct spaces and regions of keymap name."""

    def walked(nodes: list[_HierarchyNode]) -> Iterator[Location]:
        return chain.from_iterable(chain(((label, space, region),) if label == name else (), walked(children)) for label, space, region, children in nodes)

    found = tuple(dict.fromkeys(walked(keymap_hierarchy.generate())))  # type: ignore[func-returns-value]  # ty: ignore[invalid-argument-type]
    return Ok(found).filter_with(bool, lambda _: Fault.of(Reason.ABSENT, "bl_keymap_utils.keymap_hierarchy", member=name))


@cache
def _load_parameters(preset_path: str, filename: str, /) -> type:
    """Loads a bundled preset's parameter class once per session."""
    loaded = runpy.run_path(str(Path(preset_path).parent / "keymap_data" / filename))["Params"]
    match loaded:
        case type():
            return loaded
        case _:
            raise TypeError(loaded)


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


def resolved(identity: Identity, bindings: Bindings, /) -> Outcome[tuple[Row, ...]]:
    """Resolves bindings into keyconfig-data rows, probing `blender_default.py` lazily only when mouse roles or unset pie values require it."""

    def mac_bindings(rows: list[Row]) -> tuple[Row, ...]:
        data: _Keyconfig = [("", {}, {"items": rows})]
        expanded: _Keyconfig = platform_helpers.keyconfig_data_oskey_from_ctrl_for_macos(data)  # type: ignore[func-returns-value]  # ty: ignore[invalid-assignment]
        return tuple(item for _, _, block in expanded for item in block["items"])

    def rows(params: _Parameters | None) -> tuple[Row, ...]:
        def row(chord: Chord, placement: Placement) -> Row:
            match chord["type"], params:
                case Button() as role, selected if selected is not None:
                    kind, valued = role.event(selected)
                case str(named), _:
                    kind, valued = named, None
                case _:
                    raise TypeError(chord["type"])
            fallback = getattr(params, "pie_value", "PRESS") if pie(placement) else "PRESS"
            event: _EventSpec = {**chord, "type": kind, "value": chord.get("value", valued or fallback)}
            operator, pairs = placement.resolved(identity)
            return operator, event, {"properties": list(pairs)}

        bindings_data = list(starmap(row, bindings))
        return mac_bindings(bindings_data) if sys.platform == "darwin" else tuple(bindings_data)

    def pie(placement: Placement) -> bool:
        return isinstance(placement.operator, PopupTarget) and placement.operator.kind is PopupKind.PIE

    requires_roles = any(isinstance(chord["type"], Button) or ("value" not in chord and pie(placement)) for chord, placement in bindings)
    match requires_roles, bpy.context.window_manager, bpy.context.preferences:
        case False, _, _:
            return Ok(rows(None))
        case True, bpy.types.WindowManager() as manager, bpy.types.Preferences(inputs=inputs):
            return _parameters_for(manager, inputs).map(rows)
        case _:
            return Error(Fault.of(Reason.ABSENT, "bpy.context", member="window_manager"))


__all__ = ["Bindings", "Button", "Chord", "Keymap", "Location", "Row", "nesting", "resolved", "tool_keymap"]
