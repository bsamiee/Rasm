"""Darkroom color and formation controls: instant runtime film stocks (`Film`, `Film Nostalgia`, `Film Silver`) without restart, OCIO look gallery over the render proxy, LUT baking, Tone Response chart, and optional OCIO config export."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager
from functools import partial
from typing import Annotated, Final

from bl_ui.properties_render import RENDER_PT_color_management
from bl_ui.space_topbar import TOPBAR_MT_file_export
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import PyOpenColorIO

from rasm.blender.commands.invocations import Popup, Save
from rasm.blender.commands.operators import Answer, Call, Done, Operator, Unchanged
from rasm.blender.commands.placements import Placement
from rasm.blender.data.ids.references import Handle
from rasm.blender.data.lifecycle.identity import Identity, Key
from rasm.blender.data.rna.conditions import Job
from rasm.blender.data.rna.descriptors import written
from rasm.blender.data.rna.enums import choices, IconedItem
from rasm.blender.data.rna.paths import id_data, root_in, rooted, Struct
from rasm.blender.data.rna.properties import Callbacks
from rasm.blender.nodes.interface import item_key
from rasm.blender.render.color.luts import bake_chain_lut, Baking, closing, extension, LutExport, selected, ToneView
from rasm.blender.render.color.spaces import ConfigInstall, ConfigView, NO_LOOK, viewed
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
from rasm.records.faults import Fault, Outcome, paired, Reason

from ..catalog import effect_chain, tones
from ..effects.formation.display import displays, encoding, Formation, formation, reformed
from ..effects.formation.tone import film, FILM_STOCKS, STOCK

# --- [CONSTANTS] ------------------------------------------------------------------------

TONE_KINDS: Final[frozenset[Key]] = frozenset(row.kind for row in tones)
RESPONSE_KINDS: Final[frozenset[Key]] = frozenset(row.kind for row in (*tones, formation))

# --- [MODELS] ---------------------------------------------------------------------------


class FormationLook(bpy.types.PropertyGroup):
    """Look the formation's view applies, one of the OCIO looks Blender offers that view, read from the formation and written into it on each pick."""

    look: Annotated[str, bpy.props.EnumProperty(name="Look", description="Look the formation's view applies ahead of its transform", items=())]


class FilmStockChoice(bpy.types.PropertyGroup):
    """Film formation stock attached at runtime via the compositor LUT without restarting Blender."""

    stock: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Film Stock", description="Runtime negative and print film stock applied without restart", items=tuple((item.name, item.name, item.description) for item in FILM_STOCKS)
        ),
    ]


# --- [OPERATIONS] -----------------------------------------------------------------------


def config_looks(config: PyOpenColorIO.Config) -> tuple[str, ...]:
    """Returns the disabled look and every look the configuration declares, the pick's values their positions."""
    return (NO_LOOK, *config.getLookNames())


def viewing_holder(identity: Identity, scene: bpy.types.Scene) -> bpy.types.Scene | bpy.types.CompositorNodeConvertToDisplay:
    """Returns the earliest formation entry's display node, else the scene, the holder of the view a look applies to."""
    return next((node for _, node in displays(identity, scene)), scene)


def offered_looks(identity: Identity, owner: Struct, _context: bpy.types.Context | None) -> tuple[IconedItem, ...]:
    """Item rows of the looks Blender offers the holder's view, labeled by the host, each under its tile through the formation."""
    config = PyOpenColorIO.GetCurrentConfig()

    def tile(scene: bpy.types.Scene, view: DisplayView, name: str) -> int:
        record = Formation(display_view=msgspec.structs.replace(view, looks_override=None if name == NO_LOOK else name))
        return effect_chain.tiles.icon(identity, scene, item_key(LOOKS.key, name), Valued(Entry(record))).default_value(0)

    return choices(
        (name, label, option.of_optional(config.getLook(name)).map(PyOpenColorIO.Look.getDescription).default_value(""), tile(scene, view, name), index)
        for scene in id_data(bpy.types.Scene, owner).to_list()
        for holder in (viewing_holder(identity, scene),)
        for view in (viewed(holder),)
        for index, name in enumerate(config_looks(config))
        for label in (bpy.types.UILayout.enum_item_name(holder.view_settings, "look", name),)
        if label
    )


def current_look(identity: Identity, owner: Struct) -> int:
    """Returns the position of the look the holder's view applies."""
    chosen = id_data(bpy.types.Scene, owner).bind(lambda scene: option.of_optional(viewed(viewing_holder(identity, scene)).looks_override)).default_value(NO_LOOK)
    return next((index for index, look in enumerate(config_looks(PyOpenColorIO.GetCurrentConfig())) if look == chosen), 0)


@contextmanager
def look_callbacks(identity: Identity) -> Generator[Mapping[str, Callbacks[FormationLook]]]:
    """Binds the pick's items and live read, and defers each picked look's write into the formation."""

    def write(handle: Handle[bpy.types.Scene], look: str) -> Outcome[Option[str]]:
        return (
            handle
            .resolve()
            .bind(
                lambda scene: reformed(
                    identity,
                    scene,
                    lambda view: msgspec.structs.replace(view, looks_override=None if look == NO_LOOK else look),
                    lambda: written(scene, ("view_settings", "look"), look).map(lambda prior: prior.is_some()),
                )
            )
            .map(lambda wrote: Some(f"Look {look}") if wrote else NOTHING)
        )

    with identity.scheduler.deferred(write) as deferred:

        def pick(owner: Struct, value: int) -> None:
            names = config_looks(PyOpenColorIO.GetCurrentConfig())
            seq.iter(lambda item: deferred(Handle.of(item[0]), item[1]))((scene, name) for name in names[value : value + 1] for scene in id_data(bpy.types.Scene, owner).to_list())

        yield {"look": Callbacks[FormationLook](items=partial(offered_looks, identity), get=partial(current_look, identity), set=pick)}


def offered_tones(identity: Identity, _owner: Struct, context: bpy.types.Context | None) -> tuple[IconedItem, ...]:
    """Item rows of the context scene's tone entries in stack order, each titled by its effect."""
    scenes = option.of_optional(context).bind(lambda held: root_in(bpy.types.Scene, held)).to_list()
    entries = (held for scene in scenes for held in effect_chain.rows.owned(identity, scene) if held.row.kind in TONE_KINDS)
    return choices((held.entry.name, held.entry.name, held.row.title, 0, index) for index, held in enumerate(entries))


def selected_tone_entries(identity: Identity, scene: bpy.types.Scene) -> tuple[tuple[bpy.types.SceneCompositorEffect, ...], bool]:
    """Selects render-enabled pointwise tone and formation entries for `ToneResponse`."""
    entries, faults = selected(effect_chain.rows, identity, scene, Some(RESPONSE_KINDS))
    return entries, bool(faults)


# --- [COMMANDS]


@Operator.of(FilmStockChoice, icon=Some("RENDER_ANIMATION"))
def apply_film_stock(call: Call[FilmStockChoice]) -> Outcome[Answer]:
    """Apply Film, Film Nostalgia, or Film Silver immediately via the runtime compositor LUT without restarting Blender."""
    chosen = call.properties.stock

    def applied(scene: bpy.types.Scene) -> Outcome[Answer]:
        def select(entry: bpy.types.SceneCompositorEffect, *, added: bool) -> Outcome[Answer]:
            match effect_chain.rows.row(call.identity, entry):
                case Some(row) if row == film:
                    result = entered(call.identity, entry, {STOCK.key: chosen})
                    return (result.or_else_with(lambda faults: paired(Error(faults), effect_chain.rows.removed(call.identity, scene, entry.name)).map(lambda _: False)) if added else result).map(
                        lambda changed: Done(notes=(("INFO", f"Applied {chosen}"),)) if added or changed else Unchanged(reason=f"{entry.name} already uses {chosen}")
                    )
                case _:
                    return Error(Fault.of(Reason.UNMET, entry.name, member=f"Remove this tone effect before applying {chosen}"))

        return (
            option
            .of_optional(next(film.entries(call.identity, scene), None))
            .map(lambda entry: select(entry, added=False))
            .default_with(lambda: effect_chain.rows.placed(call.identity, scene, film, Entry(film.record())).bind(lambda entry: select(entry, added=True)))
        )

    return rooted(bpy.types.Scene, call.context).bind(applied)


@Operator.of(Baking, condition=Some(Job(kind="RENDER")), invoke=Some(Save[Baking](extensions=extension)), options=frozenset())
def bake_chain(call: Call[Baking]) -> Outcome[Answer]:
    """Bake the render-enabled pointwise chain entries into a LUT sampled through the compositor."""
    return bake_chain_lut(effect_chain.rows, call, formation_kind=formation.kind, preview=effect_chain.tiles.preview)


@Operator.of(
    ToneView,
    condition=Some(Job(kind="RENDER")),
    callbacks=Some(lambda identity: {"entry": Callbacks[ToneView](items=partial(offered_tones, identity))}),
    invoke=Some(Popup.dialog()),
    options=frozenset(),
)
def install_tone_view(call: Call[ToneView]) -> Outcome[Answer]:
    """Export a sampled tone entry into Blender's user OCIO configuration (optional; read on restart)."""

    def installed(scene: bpy.types.Scene, settings: ToneView) -> Outcome[Answer]:
        lattice = ToneView.lattice(settings)
        return (
            effect_chain.rows
            .found(call.identity, scene, settings.entry)
            .bind(lambda held: effect_chain.rows.pointwise(call.identity, held.entry).map(lambda _: held.entry))
            .bind(lambda entry: lattice.samples().bind(lambda plane: effect_chain.tiles.preview.sampled(call.identity, scene, (entry,), plane)))
            .bind(lambda values: ConfigInstall(views=(ConfigView(name=settings.view, description=settings.description, transform=lambda: Ok(lattice.transform(values))),)).written(call.identity))
            .map(lambda path: Done(notes=(("INFO", f"Exported OCIO view {settings.view} into {path}"),)))
        )

    return rooted(bpy.types.Scene, call.context).bind(lambda scene: installed(scene, call.properties))


# --- [COMPOSITION] ----------------------------------------------------------------------

film_install: Final = ConfigInstall(views=tuple(ConfigView(name=item.name, description=item.description, transform=stock.transform, space=Film.space) for item, stock in FILM_STOCKS.items()))
film_controls: Final = Layout(rows=tuple(OperatorButton(target=Placement(apply_film_stock, {"stock": item.name}), keywords={"text": item.name}) for item in FILM_STOCKS), container=Some(aligned))
LOOKS: Final = Attachment(key="looks", form=FormationLook, owner=bpy.types.Scene, callbacks=Some(look_callbacks))
lut_export: Final = LutExport()
tone_response: Final = ToneResponse(select=selected_tone_entries, closing=partial(closing, effect_chain.rows, formation_kind=formation.kind), encoding=encoding)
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
                Gallery(target=Member(root=LOOKS, path=("look",))),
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
