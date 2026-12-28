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
from rasm.image_data.color.installation import ConfigInstall, ConfigView
from rasm.image_data.color.views import NO_LOOK, viewed, working_space

from rasm.addons.commands.calls import Call
from rasm.addons.commands.dialogs import Popup
from rasm.addons.commands.file_browser import Save
from rasm.addons.commands.operators import Operator
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Answer, Done, Unchanged
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.forms import Callbacks
from rasm.addons.settings.attachments import Attachment
from rasm.compositing.effects.inputs import entered
from rasm.compositing.effects.recipes import Valued
from rasm.compositing.effects.records import Entry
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
from rasm.nodes.interfaces.records import item_key
from rasm.rasters.color.film import Film
from rasm.rasters.color.viewing import DisplayView
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.render_sessions.calibration.luts import bake_chain_lut, Baking, closing, extension, LutExport, selected, ToneView
from rasm.render_sessions.review.tone_response import ToneResponse

from ..catalog import effect_chain, tones
from ..effects.formation.display import current_view, displays, encoding, Formation, formation, reformed
from ..effects.formation.tone import film, FILM_STOCKS, STOCK

# --- [VALUES] ---------------------------------------------------------------------------

TONE_KINDS: Final[frozenset[Identifier]] = frozenset(row.kind for row in tones)
RESPONSE_KINDS: Final[frozenset[Identifier]] = TONE_KINDS | {formation.kind}
LOOK: Final = Descriptor(root=bpy.types.ColorManagedViewSettings, prop=bpy.types.ColorManagedViewSettings.bl_rna.properties["look"])

# --- [TYPES] ----------------------------------------------------------------------------


class FormationLook(bpy.types.PropertyGroup):
    """Look applied by the active display transform."""

    look: Annotated[str, bpy.props.EnumProperty(name="Look", description="Look the formation's view applies ahead of its transform", items=())]


class FilmStockChoice(bpy.types.PropertyGroup):
    """Negative and print stock used by the Film effect."""

    stock: Annotated[
        str, bpy.props.EnumProperty(name="Film Stock", description="Negative and print stock applied by the Film effect", items=tuple((item.name, item.name, item.description) for item in STOCK.items))
    ]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOOKS]


def _look_holder(identity: Identity, scene: bpy.types.Scene) -> bpy.types.Scene | bpy.types.CompositorNodeConvertToDisplay:
    return next((node for _, node in displays(identity, scene)), scene)


def _look_choices(settings: bpy.types.ColorManagedViewSettings) -> tuple[EnumItem, ...]:
    names = dict.fromkeys((NO_LOOK, *PyOpenColorIO.GetCurrentConfig().getLookNames()))
    member = LOOK.prop.identifier
    return enum_items((name, label, bpy.types.UILayout.enum_item_description(settings, member, name)) for name in names if (label := bpy.types.UILayout.enum_item_name(settings, member, name)))


def _with_look(name: str, view: DisplayView) -> DisplayView:
    return msgspec.structs.replace(view, looks_override=None if name == NO_LOOK else name)


@contextmanager
def _look_callbacks(identity: Identity) -> Generator[Mapping[str, Callbacks[FormationLook]]]:
    def write(handle: IdReference[bpy.types.Scene], look: str) -> Outcome[Option[str]]:
        def applied(scene: bpy.types.Scene) -> Outcome[bool]:
            return reformed(identity, scene, partial(_with_look, look), lambda: LOOK.write(scene.view_settings, look).map(lambda prior: prior.is_some()))

        return handle.resolve().bind(applied).map(lambda wrote: Some(f"Look {look}") if wrote else NOTHING)

    with identity.scheduler.deferred(write) as defer:

        def pick(owner: BpyStruct, value: int) -> None:
            selected = (
                (scene, name) for scene in owning_id(owner, bpy.types.Scene).to_list() for name, _, _, _, number in _look_choices(_look_holder(identity, scene).view_settings) if value == number
            )
            match next(selected, None):
                case scene, look:
                    defer(IdReference.of(scene), look)
                case _:
                    pass

        yield {LOOK.prop.identifier: Callbacks[FormationLook](items=partial(_offered_looks, identity), get=partial(_current_look, identity), set=pick)}


def _offered_looks(identity: Identity, owner: BpyStruct, _context: bpy.types.Context | None) -> tuple[IconedItem, ...]:
    def offered(scene: bpy.types.Scene) -> tuple[IconedItem, ...]:
        holder = _look_holder(identity, scene)
        view = current_view(identity, scene).default_with(lambda _: viewed(holder))
        return tuple(
            (name, label, description, effect_chain.tiles.icon(identity, scene, item_key(LOOKS.key, name), Valued(Entry(Formation(display_view=_with_look(name, view))))).default_value(0), number)
            for name, label, description, _, number in _look_choices(holder.view_settings)
        )

    return owning_id(owner, bpy.types.Scene).map(offered).default_value(())


def _current_look(identity: Identity, owner: BpyStruct) -> int:
    def number(settings: bpy.types.ColorManagedViewSettings) -> int:
        return next((value for name, _, _, _, value in _look_choices(settings) if name == settings.look), 0)

    return owning_id(owner, bpy.types.Scene).map(lambda scene: number(_look_holder(identity, scene).view_settings)).default_value(0)


# --- [TONES]


def _offered_tones(identity: Identity, _owner: BpyStruct, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
    scenes = option.of_optional(context).bind(lambda held: context_member(held, bpy.types.Scene).to_option()).to_list()
    entries = (held for scene in scenes for held in effect_chain.rows.owned(identity, scene) if held.row.kind in TONE_KINDS)
    return enum_items((held.entry.name, held.entry.name, held.row.title) for held in entries)


def _selected_tone_entries(identity: Identity, scene: bpy.types.Scene) -> tuple[tuple[bpy.types.SceneCompositorEffect, ...], bool]:
    entries, faults = selected(effect_chain.rows, identity, scene, Some(RESPONSE_KINDS))
    return entries, bool(faults)


# --- [COMMANDS]


@Operator.of(FilmStockChoice, icon=Some("RENDER_ANIMATION"))
def apply_film_stock(call: Call[FilmStockChoice]) -> Outcome[Answer]:
    """Apply the selected negative and print stock to the Film effect."""
    chosen = call.properties.stock
    values = {STOCK.key: chosen}
    done = Done(notes=(("INFO", f"Applied {chosen}"),))

    def applied(scene: bpy.types.Scene) -> Outcome[Answer]:
        match next(film.entries(call.identity, scene), None):
            case bpy.types.SceneCompositorEffect() as entry:
                return entered(call.identity, entry, values).map(lambda changed: done if changed else Unchanged(reason=f"{entry.name} already uses {chosen}"))
            case _:
                return (
                    effect_chain.rows
                    .placed(call.identity, scene, film, Entry(film.record()), values=values)
                    .filter_with(
                        lambda entry: effect_chain.rows.row(call.identity, entry) == Some(film),
                        lambda entry: Fault.of(Reason.UNMET, entry.name, member=f"Remove this tone effect before applying {chosen}"),
                    )
                    .map(lambda _: done)
                )

    return context_member(call.context, bpy.types.Scene).bind(applied)


@Operator.of(Baking, condition=Some(~JobRunning(kind="RENDER")), invoke=Some(Save[Baking](extensions=extension)), options=frozenset())
def bake_chain(call: Call[Baking]) -> Outcome[Answer]:
    """Bake the render-enabled pointwise chain entries into a LUT sampled through the compositor."""
    return bake_chain_lut(effect_chain.rows, call, formation_kind=formation.kind, preview=effect_chain.tiles.preview)


@Operator.of(
    ToneView,
    condition=Some(~JobRunning(kind="RENDER")),
    callbacks=Some(lambda identity: {"entry": Callbacks[ToneView](items=partial(_offered_tones, identity))}),
    invoke=Some(Popup.dialog()),
    options=frozenset(),
)
def install_tone_view(call: Call[ToneView]) -> Outcome[Answer]:
    """Export a sampled tone entry into Blender's user OCIO configuration (optional; read on restart)."""
    identity, settings = call.identity, call.properties

    def installed(scene: bpy.types.Scene) -> Outcome[Answer]:
        lattice, space = ToneView.lattice(settings), working_space()
        sampled = partial(effect_chain.tiles.preview.sampled, identity, scene)
        return (
            effect_chain.rows
            .found(identity, scene, settings.entry)
            .bind(lambda held: effect_chain.rows.pointwise(identity, held.entry).map(lambda _: held.entry))
            .bind(lambda entry: lattice.samples().bind(partial(sampled, (entry,))))
            .map(lattice.transform)
            .bind(lambda transform: ConfigInstall(views=(ConfigView(name=settings.view, description=settings.description, transform=partial(Ok, transform), space=space),)).written(identity))
            .map(lambda path: Done(notes=(("INFO", f"Exported OCIO view {settings.view} into {path}"),)))
        )

    return context_member(call.context, bpy.types.Scene).bind(installed)


# --- [COMPOSITION] ----------------------------------------------------------------------

film_install: Final = ConfigInstall(views=tuple(ConfigView(name=item.name, description=item.description, transform=stock.transform, space=Film.space) for item, stock in FILM_STOCKS.items()))
film_controls: Final = Layout(rows=tuple(OperatorButton(target=Placement(apply_film_stock, {STOCK.key: item.name}), keywords={"text": item.name}) for item in STOCK.items), container=Some(aligned))
LOOKS: Final = Attachment(key="looks", form=FormationLook, owner=bpy.types.Scene, callbacks=Some(_look_callbacks))
lut_export: Final = LutExport()
tone_response: Final = ToneResponse(select=_selected_tone_entries, closing=partial(closing, effect_chain.rows, formation_kind=formation.kind), encoding=encoding)
rows: Final = (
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

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["apply_film_stock", "film_controls", "film_install", "rows", "tone_response"]
