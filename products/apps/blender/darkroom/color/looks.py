"""Film stock, OCIO look previews, tone response, and LUT export."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager
from functools import partial
from typing import Annotated, Final

from bl_ui.properties_render import RENDER_PT_color_management
from bl_ui.space_topbar import TOPBAR_MT_file_export
import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.file_browser import SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.forms import PropertyCallbacks
from rasm.compositing.effects.presets import Valued
from rasm.compositing.effects.records import Entry
from rasm.compositing.luts.baking import bake_chain_lut, Baking, closing, extension, LutExport, selected, ToneView
from rasm.compositing.panels.tone_response import ToneResponse
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.conditions import JobRunning
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items, EnumItem, IconedItem
from rasm.datablocks.rna.structs import BpyStruct, context_member, owning_id
from rasm.editors.elements.menus import Append
from rasm.editors.elements.panels import Child, Panel
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.containers import aligned
from rasm.editors.layout.controls import Collapsible
from rasm.editors.layout.galleries import Gallery
from rasm.editors.layout.members import Member
from rasm.editors.layout.rows import Layout
from rasm.editors.layout.sections import Section
from rasm.image_data.color.configuration import ConfigView, UserConfig
from rasm.image_data.color.management import display_view, NO_LOOK, working_space
from rasm.image_data.registration import ConfigCommands
from rasm.nodes.interfaces.records import item_key
from rasm.rasters.color.film import Film
from rasm.rasters.color.viewing import DisplayView
from rasm.records.faults import combined, Outcome
from rasm.records.fields import Identifier

from ..catalog import effect_chain, tones
from ..effects.formation.display import current_view, displays, encoding, reformed, view_transform, ViewTransform
from ..effects.formation.film import film_stock, FilmStock, STOCKS

# --- [VALUES] ---------------------------------------------------------------------------

TONE_KINDS: Final[frozenset[Identifier]] = frozenset(row.kind for row in tones)
RESPONSE_KINDS: Final[frozenset[Identifier]] = TONE_KINDS | {view_transform.kind}
LOOK: Final = Descriptor(root=bpy.types.ColorManagedViewSettings, prop=bpy.types.ColorManagedViewSettings.bl_rna.properties["look"])

# --- [TYPES] ----------------------------------------------------------------------------


class FormationLook(bpy.types.PropertyGroup):
    """Look applied by the active display transform."""

    look: Annotated[str, bpy.props.EnumProperty(name="Look", description="Look the formation's view applies ahead of its transform", items=())]


class FilmStockChoice(bpy.types.PropertyGroup):
    """Negative and print stock the picture is developed on."""

    stock: Annotated[str, bpy.props.EnumProperty(name="Film Stock", description="Negative and print stock the Film Stock effect starts from", items=tuple((name, name, "") for name in STOCKS))]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOOKS]


def _look_holder(addon: Addon, scene: bpy.types.Scene) -> bpy.types.Scene | bpy.types.CompositorNodeConvertToDisplay:
    return next((node for _, node in displays(addon, scene)), scene)


def _look_choices(settings: bpy.types.ColorManagedViewSettings) -> tuple[EnumItem, ...]:
    names = dict.fromkeys((NO_LOOK, *PyOpenColorIO.GetCurrentConfig().getLookNames()))
    member = LOOK.prop.identifier
    return enum_items((name, label, bpy.types.UILayout.enum_item_description(settings, member, name)) for name in names if (label := bpy.types.UILayout.enum_item_name(settings, member, name)))


def _with_look(name: str, view: DisplayView) -> DisplayView:
    return msgspec.structs.replace(view, looks_override=None if name == NO_LOOK else name)


@contextmanager
def _look_callbacks(addon: Addon) -> Generator[Mapping[str, PropertyCallbacks[FormationLook]]]:
    def write(handle: IdReference[bpy.types.Scene], look: str) -> Outcome[Option[str]]:
        def applied(scene: bpy.types.Scene) -> Outcome[bool]:
            return reformed(addon, scene, partial(_with_look, look), lambda: LOOK.write(scene.view_settings, look).map(lambda prior: prior.is_some()))

        return handle.resolve().bind(applied).map(lambda wrote: Some(f"Look {look}") if wrote else NOTHING)

    with addon.scheduler.deferred(write) as defer:

        def pick(owner: BpyStruct, value: int) -> None:
            selected = ((scene, name) for scene in owning_id(owner, bpy.types.Scene).to_list() for name, _, _, _, number in _look_choices(_look_holder(addon, scene).view_settings) if value == number)
            match next(selected, None):
                case scene, look:
                    defer(IdReference.of(scene), look)
                case _:
                    pass

        yield {LOOK.prop.identifier: PropertyCallbacks[FormationLook](items=partial(_offered_looks, addon), get=partial(_current_look, addon), set=pick)}


def _offered_looks(addon: Addon, owner: BpyStruct, _context: bpy.types.Context | None) -> tuple[IconedItem, ...]:
    def offered(scene: bpy.types.Scene) -> tuple[IconedItem, ...]:
        holder = _look_holder(addon, scene)
        view = current_view(addon, scene).default_with(lambda _: display_view(holder))
        return tuple(
            (name, label, description, effect_chain.tiles.icon(addon, scene, item_key(LOOKS.key, name), Valued(Entry(ViewTransform(display_view=_with_look(name, view))))).default_value(0), number)
            for name, label, description, _, number in _look_choices(holder.view_settings)
        )

    return owning_id(owner, bpy.types.Scene).map(offered).default_value(())


def _current_look(addon: Addon, owner: BpyStruct) -> int:
    def number(settings: bpy.types.ColorManagedViewSettings) -> int:
        return next((value for name, _, _, _, value in _look_choices(settings) if name == settings.look), 0)

    return owning_id(owner, bpy.types.Scene).map(lambda scene: number(_look_holder(addon, scene).view_settings)).default_value(0)


# --- [TONES]


def _offered_tones(addon: Addon, _owner: BpyStruct, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
    scenes = option.of_optional(context).bind(lambda held: context_member(held, bpy.types.Scene).to_option()).to_list()
    entries = (held for scene in scenes for held in effect_chain.rows.owned(addon, scene) if held.row.kind in TONE_KINDS)
    return enum_items((held.entry.name, held.entry.name, held.row.title) for held in entries)


def _selected_tone_entries(addon: Addon, scene: bpy.types.Scene) -> tuple[tuple[bpy.types.SceneCompositorEffect, ...], bool]:
    entries, faults = selected(effect_chain.rows, addon, scene, Some(RESPONSE_KINDS))
    return entries, bool(faults)


# --- [COMMANDS]


@Operator.of(FilmStockChoice, icon="RENDER_ANIMATION")
def apply_film_stock(call: Call[FilmStockChoice]) -> Outcome[OperatorResult]:
    """Develop the picture on the selected negative and print stock, in place of any other tone mapper."""
    chosen, rows = call.properties.stock, effect_chain.rows

    def applied(scene: bpy.types.Scene, record: FilmStock) -> Outcome[OperatorResult]:
        rival = next((held.entry.name for held in rows.owned(call.addon, scene) if held.row.kind in TONE_KINDS - {film_stock.kind}), None)
        cleared = Ok(None) if rival is None else rows.removed(call.addon, scene, rival)
        return cleared.bind(lambda _: rows.assigned(call.addon, scene, record)).map(lambda _: Finished(reports=(("INFO", f"Developed on {chosen}"),)))

    return combined(context_member(call.context, bpy.types.Scene), FilmStock.of(STOCKS[chosen])).bind(applied)


@Operator.of(Baking, condition=~JobRunning(kind="RENDER"), invoke=SaveFile[Baking](extensions=extension), options=frozenset())
def bake_chain(call: Call[Baking]) -> Outcome[OperatorResult]:
    """Bake the render-enabled pointwise chain entries into a LUT sampled through the compositor."""
    return bake_chain_lut(effect_chain.rows, call, formation_kind=view_transform.kind, preview=effect_chain.tiles.preview)


@Operator.of(
    ToneView, condition=~JobRunning(kind="RENDER"), callbacks=lambda addon: {"entry": PropertyCallbacks[ToneView](items=partial(_offered_tones, addon))}, invoke=Popup.dialog(), options=frozenset()
)
def install_tone_view(call: Call[ToneView]) -> Outcome[OperatorResult]:
    """Export a sampled tone entry into Blender's user OCIO configuration (optional; read on restart)."""
    addon, settings = call.addon, call.properties

    def installed(scene: bpy.types.Scene) -> Outcome[OperatorResult]:
        lattice, space = ToneView.lattice(settings), working_space()
        sampled = partial(effect_chain.tiles.preview.sampled, addon, scene)
        return (
            effect_chain.rows
            .found(addon, scene, settings.entry)
            .bind(lambda held: effect_chain.rows.pointwise(addon, held.entry).map(lambda _: held.entry))
            .bind(lambda entry: lattice.samples().bind(partial(sampled, (entry,))))
            .map(lattice.transform)
            .bind(lambda transform: UserConfig(views=(ConfigView(name=settings.view, description=settings.description, transform=partial(Ok, transform), space=space),)).install(addon.manifest.id))
            .map(lambda path: Finished(reports=(("INFO", f"Exported OCIO view {settings.view} into {path}"),)))
        )

    return context_member(call.context, bpy.types.Scene).bind(installed)


# --- [COMPOSITION] ----------------------------------------------------------------------

film_install: Final = ConfigCommands(
    config=UserConfig(views=tuple(ConfigView(name=name, description=f"{name} negative printed and projected", transform=stock.transform, space=Film.space) for name, stock in STOCKS.items()))
)
film_controls: Final = Layout(rows=tuple(OperatorButton(target=OperatorCall(apply_film_stock, {"stock": name}), keywords={"text": name}) for name in STOCKS), container=Some(aligned))
LOOKS: Final = Attachment(key="looks", form=FormationLook, owner=bpy.types.Scene, callbacks=_look_callbacks)
lut_export: Final = LutExport()
tone_response: Final = ToneResponse(select=_selected_tone_entries, closing=partial(closing, effect_chain.rows, formation_kind=view_transform.kind), encoding=encoding)
declarations: Final = (
    lut_export,
    tone_response,
    ToneResponse.header_row(),
    Append(target=TOPBAR_MT_file_export, rows=(OperatorButton(target=bake_chain), OperatorButton(target=lut_export.strip_baking))),
    Panel(
        section=Section(
            key="image_formation",
            rows=(
                film_controls,
                Gallery(target=Member(root=LOOKS, path=(LOOK.prop.identifier,))),
                effect_chain.stack_editor.look,
                Collapsible(
                    key=Some("ocio_config_export"),
                    title=Some("System OCIO Config Export"),
                    default_closed=True,
                    rows=(
                        Layout(rows=(OperatorButton(target=film_install.installing), OperatorButton(target=install_tone_view), OperatorButton(target=film_install.removing)), container=Some(aligned)),
                    ),
                ),
            ),
        ),
        at=Child(parent=RENDER_PT_color_management),
    ),
)
