"""Darkroom color and formation controls: instant runtime film stocks (`Film`, `Film Nostalgia`, `Film Silver`) without restart, OCIO look gallery over the render proxy, LUT baking, Tone Response chart, and optional OCIO config export."""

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

from rasm.blender.commands.invocations import Popup, Save
from rasm.blender.commands.operators import Answer, Call, Done, Operator, Unchanged
from rasm.blender.commands.placements import Placement
from rasm.blender.data.ids.references import Handle
from rasm.blender.data.lifecycle.identity import Identity, Key
from rasm.blender.data.rna.conditions import Job
from rasm.blender.data.rna.descriptors import Descriptor
from rasm.blender.data.rna.enums import choices, IconedItem
from rasm.blender.data.rna.paths import id_data, root_in, rooted, Struct
from rasm.blender.data.rna.properties import Callbacks
from rasm.blender.nodes.interface import item_key
from rasm.blender.render.color.luts import bake_chain_lut, Baking, closing, extension, LutExport, selected, ToneView
from rasm.blender.render.color.spaces import ConfigInstall, ConfigView, NO_LOOK, viewed, working_space
from rasm.blender.render.compositor.effects import Entry
from rasm.blender.render.compositor.inputs import entered
from rasm.blender.render.compositor.recipes import Valued
from rasm.blender.render.review.scopes import ToneResponse
from rasm.blender.settings.attachments import Attachment
from rasm.blender.ui.elements.menus import Append
from rasm.blender.ui.elements.panels import Child, Panel
from rasm.blender.ui.layout.members import Member
from rasm.blender.ui.layout.rows import aligned, Collapsible, Layout, OperatorButton
from rasm.blender.ui.layout.sections import Section
from rasm.blender.ui.layout.templates import Gallery
from rasm.imaging.color.film import Film
from rasm.imaging.color.processors import DisplayView
from rasm.records.faults import Fault, Outcome, Reason

from ..catalog import effect_chain, tones
from ..effects.formation.display import current_view, displays, encoding, Formation, formation, reformed
from ..effects.formation.tone import film, FILM_STOCKS, STOCK

# --- [CONSTANTS] ------------------------------------------------------------------------

TONE_KINDS: Final[frozenset[Key]] = frozenset(row.kind for row in tones)
RESPONSE_KINDS: Final[frozenset[Key]] = TONE_KINDS | {formation.kind}
LOOK: Final = Descriptor(root=bpy.types.ColorManagedViewSettings, prop=bpy.types.ColorManagedViewSettings.bl_rna.properties["look"])

# --- [MODELS] ---------------------------------------------------------------------------


class FormationLook(bpy.types.PropertyGroup):
    """Look the formation's view applies, one of the OCIO looks Blender offers that view, read from the formation and written into it on each pick."""

    look: Annotated[str, bpy.props.EnumProperty(name="Look", description="Look the formation's view applies ahead of its transform", items=())]


class FilmStockChoice(bpy.types.PropertyGroup):
    """Film formation stock attached at runtime via the compositor LUT without restarting Blender."""

    stock: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Film Stock", description="Runtime negative and print film stock applied without restart", items=tuple((item.name, item.name, item.description) for item in STOCK.items)
        ),
    ]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _look_names() -> tuple[str, ...]:
    return tuple(dict.fromkeys((NO_LOOK, *PyOpenColorIO.GetCurrentConfig().getLookNames())))


def _look_holder(identity: Identity, scene: bpy.types.Scene) -> bpy.types.Scene | bpy.types.CompositorNodeConvertToDisplay:
    return next((node for _, node in displays(identity, scene)), scene)


def _with_look(name: str, view: DisplayView) -> DisplayView:
    return msgspec.structs.replace(view, looks_override=None if name == NO_LOOK else name)


def _offered_looks(identity: Identity, owner: Struct, _context: bpy.types.Context | None) -> tuple[IconedItem, ...]:
    def offered(scene: bpy.types.Scene) -> tuple[IconedItem, ...]:
        holder = _look_holder(identity, scene)
        settings, member = holder.view_settings, LOOK.prop.identifier
        view = current_view(identity, scene).default_with(lambda _: viewed(holder))
        return choices(
            (
                name,
                label,
                bpy.types.UILayout.enum_item_description(settings, member, name),
                effect_chain.tiles.icon(identity, scene, item_key(LOOKS.key, name), Valued(Entry(Formation(display_view=_with_look(name, view))))).default_value(0),
                index,
            )
            for index, name in enumerate(_look_names())
            if (label := bpy.types.UILayout.enum_item_name(settings, member, name))
        )

    return id_data(bpy.types.Scene, owner).map(offered).default_value(())


def _current_look(identity: Identity, owner: Struct) -> int:
    chosen = id_data(bpy.types.Scene, owner).map(lambda scene: _look_holder(identity, scene).view_settings.look).default_value(NO_LOOK)
    return next((index for index, look in enumerate(_look_names()) if look == chosen), 0)


@contextmanager
def _look_callbacks(identity: Identity) -> Generator[Mapping[str, Callbacks[FormationLook]]]:
    def write(handle: Handle[bpy.types.Scene], look: str) -> Outcome[Option[str]]:
        def applied(scene: bpy.types.Scene) -> Outcome[bool]:
            return reformed(identity, scene, partial(_with_look, look), lambda: LOOK.write(scene.view_settings, look).map(lambda prior: prior.is_some()))

        return handle.resolve().bind(applied).map(lambda wrote: Some(f"Look {look}") if wrote else NOTHING)

    with identity.scheduler.deferred(write) as defer:

        def pick(owner: Struct, value: int) -> None:
            match id_data(bpy.types.Scene, owner), dict(enumerate(_look_names())).get(value):
                case Some(scene), str(look):
                    defer(Handle.of(scene), look)
                case _:
                    pass

        yield {LOOK.prop.identifier: Callbacks[FormationLook](items=partial(_offered_looks, identity), get=partial(_current_look, identity), set=pick)}


def _offered_tones(identity: Identity, _owner: Struct, context: bpy.types.Context | None) -> tuple[IconedItem, ...]:
    scenes = option.of_optional(context).bind(lambda held: root_in(bpy.types.Scene, held)).to_list()
    entries = (held for scene in scenes for held in effect_chain.rows.owned(identity, scene) if held.row.kind in TONE_KINDS)
    return choices((held.entry.name, held.entry.name, held.row.title, 0, index) for index, held in enumerate(entries))


def _selected_tone_entries(identity: Identity, scene: bpy.types.Scene) -> tuple[tuple[bpy.types.SceneCompositorEffect, ...], bool]:
    entries, faults = selected(effect_chain.rows, identity, scene, Some(RESPONSE_KINDS))
    return entries, bool(faults)


# --- [COMMANDS]


@Operator.of(FilmStockChoice, icon=Some("RENDER_ANIMATION"))
def apply_film_stock(call: Call[FilmStockChoice]) -> Outcome[Answer]:
    """Apply Film, Film Nostalgia, or Film Silver immediately via the runtime compositor LUT without restarting Blender."""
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

    return rooted(bpy.types.Scene, call.context).bind(applied)


@Operator.of(Baking, condition=Some(Job(kind="RENDER")), invoke=Some(Save[Baking](extensions=extension)), options=frozenset())
def bake_chain(call: Call[Baking]) -> Outcome[Answer]:
    """Bake the render-enabled pointwise chain entries into a LUT sampled through the compositor."""
    return bake_chain_lut(effect_chain.rows, call, formation_kind=formation.kind, preview=effect_chain.tiles.preview)


@Operator.of(
    ToneView,
    condition=Some(Job(kind="RENDER")),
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

    return rooted(bpy.types.Scene, call.context).bind(installed)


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
                effect_chain.stacks.look,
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
