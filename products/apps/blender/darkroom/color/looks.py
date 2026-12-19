"""Darkroom color and formation controls: instant runtime film stocks (`Film`, `Film Nostalgia`, `Film Silver`) without restart, OCIO look gallery over the render proxy, LUT baking, Tone Response chart, and optional OCIO config export."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager, nullcontext
from functools import partial
from typing import Annotated, Final

from bl_ui.properties_render import RENDER_PT_color_management
from bl_ui.space_topbar import TOPBAR_MT_file_export
import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import PyOpenColorIO

from rasm.blender.commands.invocations import Popup, Save
from rasm.blender.commands.operators import Answer, Call, Done, Empty, Operator, Placement
from rasm.blender.data.ids.ids import Handle
from rasm.blender.data.lifecycle.identity import Identity, Key
from rasm.blender.data.rna.conditions import Job
from rasm.blender.data.rna.descriptors import written
from rasm.blender.data.rna.paths import id_data, root_in, rooted, Struct
from rasm.blender.data.rna.properties import Callbacks, choices, IconedItem
from rasm.blender.nodes.interface import item_key
from rasm.blender.render.color.luts import bake_chain_lut, Baking, closing, extension, lattice_of, LutExport, selected, ToneView
from rasm.blender.render.color.spaces import ConfigInstall, ConfigView, NO_LOOK, viewed
from rasm.blender.render.compositor.effects import entered, Entry
from rasm.blender.render.compositor.recipes import Valued
from rasm.blender.render.previews.runtime import PreviewScene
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
from rasm.records import joined, Outcome

from ..catalog import chain, stacks, tiles, tones
from ..effects.formation.display import displays, encoding, Formation, formation, reformed
from ..effects.formation.tone import film, FILM_STOCKS, FilmTone, STOCK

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
            name="Film Stock", description="Runtime negative and print film stock applied without restart", items=tuple((item.name, item.name, item.description) for _, item, _ in FILM_STOCKS)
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
        return tiles.icon(identity, scene, item_key(LOOKS.key, name), Valued(structure=Entry(record=record))).default_value(0)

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
    return config_looks(PyOpenColorIO.GetCurrentConfig()).index(
        id_data(bpy.types.Scene, owner).bind(lambda scene: option.of_optional(viewed(viewing_holder(identity, scene)).looks_override)).default_value(NO_LOOK)
    )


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
            seq.iter(lambda scene: deferred(Handle.of(scene), config_looks(PyOpenColorIO.GetCurrentConfig())[value]))(id_data(bpy.types.Scene, owner).to_list())

        yield {"look": Callbacks[FormationLook](items=partial(offered_looks, identity), get=partial(current_look, identity), set=pick)}


def offered_tones(identity: Identity, _owner: Struct, context: bpy.types.Context | None) -> tuple[IconedItem, ...]:
    """Item rows of the context scene's tone entries in stack order, each titled by its effect."""
    scenes = option.of_optional(context).bind(lambda held: root_in(bpy.types.Scene, held)).to_list()
    entries = (held for scene in scenes for held in chain.owned(identity, scene) if held.row.kind in TONE_KINDS)
    return choices(tuple((held.entry.name, held.entry.name, held.row.title, 0, index) for index, held in enumerate(entries)))


def selected_tone_entries(identity: Identity, scene: bpy.types.Scene) -> tuple[tuple[bpy.types.SceneCompositorEffect, ...], bool]:
    """Selects render-enabled pointwise tone and formation entries for `ToneResponse`."""
    entries, faults = selected(chain, identity, scene, Some(RESPONSE_KINDS))
    return entries, bool(faults)


def tone_closing(identity: Identity, scene: bpy.types.Scene, entries: tuple[bpy.types.SceneCompositorEffect, ...]) -> Option[DisplayView]:
    """Returns the scene view closing `entries` when `Formation` is absent."""
    return closing(chain, identity, scene, entries, formation_kind=formation.kind)


# --- [COMMANDS]


@Operator.of(FilmStockChoice, icon=Some("RENDER_ANIMATION"))
def apply_film_stock(call: Call[FilmStockChoice]) -> Outcome[Answer]:
    """Apply Film, Film Nostalgia, or Film Silver immediately via the runtime compositor LUT without restarting Blender."""
    chosen = call.properties.stock

    def applied(scene: bpy.types.Scene) -> Outcome[Answer]:
        return (
            chain
            .placed(call.identity, scene, film, Entry(record=FilmTone()))
            .bind(lambda entry: entered(call.identity, entry, {STOCK.key: chosen}))
            .map(lambda _: Done(notes=(("INFO", f"Applied {chosen}"),)))
        )

    return rooted(bpy.types.Scene, call.context).bind(applied)


@Operator.of(Baking, condition=Some(Job(kind="RENDER")), invoke=Some(Save[Baking](extensions=extension)), options=frozenset())
def bake_chain(call: Call[Baking]) -> Outcome[Answer]:
    """Bake the render-enabled pointwise chain entries into a LUT sampled through the compositor."""
    return bake_chain_lut(chain, call, formation_kind=formation.kind).map(lambda done: done)


TONE_VIEW: Final = Attachment(
    key="tone_view", form=ToneView, owner=bpy.types.WindowManager, callbacks=Some(lambda identity: nullcontext({"entry": Callbacks[ToneView](items=partial(offered_tones, identity))}))
)


@Operator.of(Empty, condition=Some(Job(kind="RENDER")), invoke=Some(Popup(partial(bpy.types.WindowManager.invoke_props_dialog))), draw=Some(TONE_VIEW.fields), options=frozenset())
def install_tone_view(call: Call[Empty]) -> Outcome[Answer]:
    """Export a sampled tone entry into Blender's user OCIO configuration (optional; read on restart)."""

    def installed(scene: bpy.types.Scene, settings: ToneView) -> Outcome[Answer]:
        lattice = lattice_of(settings)
        return (
            chain
            .found(call.identity, scene, settings.entry)
            .bind(lambda held: chain.pointwise(call.identity, held.entry).map(lambda _: held.entry))
            .bind(lambda entry: lattice.samples().bind(lambda plane: PreviewScene().sampled(call.identity, scene, (entry,), plane)))
            .bind(lambda values: ConfigInstall(views=(ConfigView(name=settings.view, description=settings.description, transform=lambda: Ok(lattice.transform(values))),)).written(call.identity))
            .map(lambda path: Done(notes=(("INFO", f"Exported OCIO view {settings.view} into {path}"),)))
        )

    settings = rooted(bpy.types.WindowManager, call.context).bind(lambda manager: TONE_VIEW.read(call.identity, manager))
    return joined(installed, rooted(bpy.types.Scene, call.context), settings)


# --- [COMPOSITION] ----------------------------------------------------------------------

film_install: Final = ConfigInstall(views=tuple(ConfigView(name=item.name, description=item.description, transform=stock.transform, space=Film.space) for _, item, stock in FILM_STOCKS))
film_controls: Final = Layout(rows=tuple(OperatorButton(target=Placement(apply_film_stock, {"stock": item.name}), keywords={"text": item.name}) for _, item, _ in FILM_STOCKS), container=Some(aligned))
LOOKS: Final = Attachment(key="looks", form=FormationLook, owner=bpy.types.Scene, callbacks=Some(look_callbacks))
lut_export: Final = LutExport()
tone_response: Final = ToneResponse(select=selected_tone_entries, closing=tone_closing, encoding=encoding)
rows: Final = (
    lut_export,
    TONE_VIEW,
    tone_response,
    ToneResponse.header_row(),
    Append(target=TOPBAR_MT_file_export, rows=(OperatorButton(target=bake_chain), OperatorButton(target=lut_export.strip_baking))),
    Panel(
        section=Section(
            key="image_formation",
            rows=(
                film_controls,
                Gallery(target=Member(root=LOOKS, path=("look",))),
                stacks.look,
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

__all__ = ["FilmStockChoice", "FormationLook", "apply_film_stock", "bake_chain", "film_controls", "film_install", "install_tone_view", "lut_export", "rows", "tone_response"]
