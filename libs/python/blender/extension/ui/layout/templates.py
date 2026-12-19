"""Rows drawn through `UILayout` templates over located data, with strictly off-draw scheduled preview rendering."""

from collections.abc import Callable, Generator, Hashable, Mapping
from contextlib import contextmanager
from dataclasses import dataclass, field
from functools import cached_property, partial
from typing import Annotated, override, Self, TYPE_CHECKING, TypedDict

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import Outcome
from rasm.records.fields import label

from ...commands.keymaps import Keymap
from ...commands.operators import Done
from ...data.lifecycle.acquisitions import Tier
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions
from ...data.rna.enums import choices, IconedItem, offered
from ...data.rna.paths import id_data, Struct
from ...data.rna.properties import Callbacks
from ...settings.attachments import Attachment
from ..drawing.canvas import Canvas, PROGRAMS
from ..drawing.handlers import Part, Refresh, refreshing
from ..drawing.offscreen import Offscreen
from ..resources.icons import IconValue
from ..resources.previews import PREVIEWS
from ..resources.theme import Metrics
from ..screens.areas import AreaRef, Located, region_in
from .members import LocatedMembers, Member
from .presets import CATALOGS, Listing, StoreCommand
from .rows import ConditionalRow, gridded, Property, RowDraw

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------


class Preview(Property, frozen=True, kw_only=True):
    """Data-block pointer drawn as its `template_preview` shaded preview where the host renders one, else as the ID's own preview image."""

    show_buttons: bool = True
    parent: bpy.types.ID | None = None
    slot: bpy.types.TextureSlot | None = None
    preview_id: str = ""
    icon_scale: float = 1.0

    @override
    def shown(self, _identity: Identity, _icon: Option[IconValue], held: LocatedMembers, layout: bpy.types.UILayout, _holder: Struct, _context: bpy.types.Context, /) -> None:
        """Draws the located data-block's shaded preview or icon."""
        match getattr(*held[0][1]):
            case bpy.types.Material() | bpy.types.Texture() | bpy.types.World() | bpy.types.Light() | bpy.types.FreestyleLineStyle() as data:
                layout.template_preview(data, show_buttons=self.show_buttons, parent=self.parent, slot=self.slot, preview_id=self.preview_id)
            case bpy.types.ID() as data:
                seq.iter(lambda preview: layout.template_icon(preview.icon_id, scale=self.icon_scale))(option.of_optional(data.preview_ensure()).to_list())
            case _:
                pass


class ImageFormat(Property, frozen=True, kw_only=True):
    """Image format settings through `template_image_settings`, then view settings while the owning scene renders multiview."""

    color_management: bool = False

    @override
    def shown(self, _identity: Identity, _icon: Option[IconValue], held: LocatedMembers, layout: bpy.types.UILayout, _holder: Struct, _context: bpy.types.Context, /) -> None:
        """Draws the located settings and their views under a multiview owner scene."""
        match getattr(*held[0][1]):
            case bpy.types.ImageFormatSettings() as settings:
                layout.template_image_settings(settings, color_management=self.color_management)
                seq.iter(lambda _: layout.template_image_views(settings))(id_data(bpy.types.Scene, settings).filter(lambda scene: scene.render.use_multiview).to_list())
            case _:
                pass


class GalleryScale(TypedDict, total=False):
    """Native preview scale in the row and in the selection popup."""

    scale: float
    scale_popup: float


class Gallery(Property, frozen=True, kw_only=True):
    """Enum of preview icons drawn through `template_icon_view` in the value cell beside the enum's name."""

    show_labels: bool = True
    sizes: GalleryScale | None = None

    @override
    def shown(self, _identity: Identity, _icon: Option[IconValue], held: LocatedMembers, layout: bpy.types.UILayout, _holder: Struct, _context: bpy.types.Context, /) -> None:
        """Draws the located enum's icons in the value cell under its name in the label cell."""
        member, at = held[0]
        value = gridded(member.prop.name, layout, text_ctxt=member.prop.translation_context)
        value.template_icon_view(*at, show_labels=self.show_labels, **(self.sizes or {}))


class Pick(bpy.types.PropertyGroup):
    """Preset a gallery shows by its stem, each gallery declaring the enum of its own presets in a subclass."""

    picked: Annotated[str, bpy.props.StringProperty(name="Picked", description="Stem of the preset the gallery shows", options={"HIDDEN"})]
    preset: str


class PresetGallery[T: msgspec.Struct](ConditionalRow, frozen=True, kw_only=True, dict=True):
    """Listing presets as a gallery of preview icons backed by the listing's cached preset index."""

    listing: Listing[T]
    tile: Callable[[Identity, bpy.types.Context | None, T], Option[int]]

    @cached_property
    def attachment(self) -> Attachment[Pick]:
        """Window manager pick of the shown preset, its items read from the cached listing catalog."""
        key = self.listing.preset.key
        named = label(key)
        form: type[Pick] = type(
            f"Pick_{key}", (Pick,), {"__doc__": f"{named} preset the gallery shows", "__annotations__": {"preset": bpy.props.EnumProperty(name=named, description="Preset to apply", items=())}}
        )
        return Attachment(key=f"{key}_pick", form=form, owner=bpy.types.WindowManager, callbacks=Some(self.picking))

    def presets(self, identity: Identity, context: bpy.types.Context | None) -> tuple[IconedItem, ...]:
        """Item rows of the cached presets that load, each under its preview icon over the context."""
        preset = self.listing.preset
        catalog = self.listing.catalog(identity)
        sources = {stem: source for stem, source, _ in catalog}
        values = {stem: held for stem, _, outcome in catalog for held in outcome.to_option().to_list()}
        return choices(
            tuple((stem, name, description, self.tile(identity, context, values[stem]).default_value(0), number) for stem, name, description, _, number in preset.entries(sources) if stem in values)
        )

    def stem_numbers(self, identity: Identity) -> tuple[tuple[str, int], ...]:
        """Returns cached `(stem, enum_number)` pairs without re-invoking tile preview lookups."""
        preset = self.listing.preset
        catalog = self.listing.catalog(identity)
        sources = {stem: source for stem, source, _ in catalog}
        loaded = frozenset(stem for stem, _, outcome in catalog if outcome.is_ok())
        return tuple((stem, number) for stem, _, _, _, number in preset.entries(sources) if stem in loaded)

    def pick(self, identity: Identity, owner: Pick) -> int:
        """Returns the gallery value of the picked preset from the cached stem index."""
        pairs = self.stem_numbers(identity)
        return next((number for stem, number in pairs if owner.picked == stem), pairs[0][1] if pairs else 0)

    @contextmanager
    def picking(self, identity: Identity) -> Generator[Mapping[str, Callbacks[Pick]]]:
        """Yields the pick's item, read, and write callbacks while the deferred apply each pick queues stands."""
        title = self.listing.commands[StoreCommand.APPLY].title

        def applied(stem: str) -> Outcome[Option[str]]:
            return self.listing.preset.loaded(identity, stem).bind(partial(self.listing.applied, bpy.context)).map(lambda answer: Some(title) if isinstance(answer, Done) else NOTHING)

        def picked(owner: Pick, value: int) -> None:
            def applied_pick(stem: str) -> None:
                owner.picked = stem
                deferred(stem)

            seq.iter(applied_pick)(stem for stem, number in self.stem_numbers(identity) if number == value)

        with identity.scheduler.deferred(applied) as deferred:
            yield {"preset": Callbacks(items=lambda _owner, context: offered(self.presets(identity, context)), get=partial(self.pick, identity), set=picked)}

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires the pick and its preset catalog scope."""
        return (CATALOGS, self.attachment)

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Warms the listing catalog once and realizes the gallery over the pick."""
        self.listing.refresh(identity)
        return Gallery(target=Member(root=self.attachment, path=("preset",))).drawn(identity)


@dataclass(frozen=True, slots=True, kw_only=True)
class PictureRenderStep[S]:
    """Deduplicated off-draw work step rendering a `Picture` into `PREVIEWS` and tagging only its owning region."""

    slot: Hashable
    key: Hashable
    ref: AreaRef
    region_type: "rna_enums.RegionTypeItems"
    picture: "Picture[S]" = field(compare=False)
    identity: Identity = field(compare=False)

    def advanced(self) -> Outcome[Option[Self]]:
        """Renders off-draw when `PREVIEWS` still misses `(slot, key)`, tagging only the owning region on completion."""
        previews = PREVIEWS[self.identity]
        if previews.read(self.slot, self.key).is_some():
            return Ok(NOTHING)

        def render_in(located: Located) -> Outcome[Option[Self]]:
            match region_in(located.area, self.region_type):
                case Ok(region):
                    with msgspec.structs.replace(located, region=Some(region)).override:
                        canvas = Canvas.of(located.area, region)
                        return self.picture.rendered(canvas).bind(lambda plane: previews.written(self.slot, self.key, plane, notify=Some(self.picture.tag_owners))).map(lambda _: NOTHING)
                case _:
                    return Ok(NOTHING)

        return Located.resolve(self.ref).map(render_in).default_value(Ok(NOTHING))


class Picture[S](ConditionalRow, frozen=True, kw_only=True, dict=True):
    """Part rendered strictly off-draw via `Scheduler` into `PREVIEWS`; `Panel.draw()` only reads cached `icon_id` and tags only the owning region."""

    slot: Hashable
    part: Part[S]
    size: Callable[[Metrics], tuple[int, int]]
    scale: float
    refreshes: tuple[Refresh, ...] = ()

    @cached_property
    def _owners(self) -> set[tuple[AreaRef, "rna_enums.RegionTypeItems"]]:
        """Owning `(AreaRef, region_type)` locations that have drawn this picture, tagged selectively on refresh."""
        return set()

    def tag_owners(self) -> Outcome[None]:
        """Tags only regions that previously displayed this picture via `Region.tag_redraw()`."""

        def tag_one(entry: tuple[AreaRef, "rna_enums.RegionTypeItems"]) -> None:
            ref, region_type = entry
            match Located.resolve(ref).bind(lambda live: region_in(live.area, region_type).to_option()):
                case Some(region):
                    region.tag_redraw()
                case _:
                    self._owners.discard(entry)

        seq.iter(tag_one)(tuple(self._owners))
        return Ok(None)

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Owns preview collection, draw programs, owner-tracking scope, and refresh sources."""

        def refreshed() -> Outcome[None]:
            return PREVIEWS[identity].dropped(self.slot, notify=Some(self.tag_owners)).bind(lambda _: self.tag_owners())

        @contextmanager
        def owners_scope() -> Generator[Outcome[None]]:
            try:
                yield Ok(None)
            finally:
                self._owners.clear()

        return (PREVIEWS, PROGRAMS, (Tier.RESOURCES, owners_scope()), *refreshing(identity, self.refreshes, refreshed))

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Returns the draw reading cached `icon_id` from `PREVIEWS` and scheduling missing previews off-draw."""
        return Ok(partial(self.shown, identity))

    def rendered(self, canvas: Canvas) -> Outcome[Option[NDArray[numpy.float32]]]:
        """Renders the part's current state off-draw at its size in the canvas's metrics and theme, Nothing while the part holds no state."""
        width, height = self.size(canvas.metrics)
        return self.part.read(canvas.metrics).bind(
            lambda found: found.map(lambda state: Offscreen(width=width, height=height).drawn(canvas, lambda pixels: self.part.drawn(state, pixels)).map(Some)).default_value(Ok(NOTHING))
        )

    def shown(self, identity: Identity, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Reads cached `icon_id` from `PREVIEWS` (zero `Offscreen` draws or GPU allocations in `draw()`) and enqueues missing previews on `Scheduler`."""
        metrics = Metrics.read()
        previews = PREVIEWS[identity]
        key = (metrics.scale, metrics.pixel_size)
        owner: Option[tuple[AreaRef, rna_enums.RegionTypeItems]] = NOTHING
        match context.window, context.area, context.region:
            case bpy.types.Window() as window, bpy.types.Area() as area, bpy.types.Region() as region:
                owner = AreaRef.of(window, area).map(lambda ref: (ref, region.type))
                seq.iter(self._owners.add)(owner.to_list())
            case _:
                pass
        match previews.read(self.slot, key):
            case Some(Some(preview)):
                layout.template_icon(icon_value=preview.icon_id, scale=self.scale)
            case Some(_):
                return
            case _:
                seq.iter(lambda stale: layout.template_icon(icon_value=stale.icon_id, scale=self.scale))(previews.get(self.slot).to_list())
                match owner:
                    case Some((ref, region_type)) if not bpy.app.background:
                        step = PictureRenderStep(slot=self.slot, key=key, ref=ref, region_type=region_type, picture=self, identity=identity)
                        identity.telemetry.faulted(identity.scheduler.waiting(step))
                    case _:
                        return


class Shortcut(ConditionalRow, frozen=True, kw_only=True):
    """User keymap items of a keymap as key caps."""

    keymap: Keymap

    def drawn(self, _identity: Identity, /) -> Outcome[RowDraw]:
        """Returns key caps reading user keymap items each draw."""
        return Ok(self.shown)

    def shown(self, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws one key cap per user keymap item under the operator name the host translates."""
        seq.iter(lambda item: layout.template_event_from_keymap_item(item, text=item.name, translate=False))(item for _, item in self.keymap.counterparts(context))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Gallery", "ImageFormat", "Picture", "PresetGallery", "Preview", "Shortcut"]
