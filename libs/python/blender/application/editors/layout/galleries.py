"""Draw native thumbnail and preset selection galleries."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager
from functools import cached_property, partial
from typing import Annotated, override, TypedDict

import bpy
from expression import NOTHING, Option, Some
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.operators.results import Finished
from rasm.addons.registration.declarations import Declarations
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.forms import PropertyCallbacks
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import IconedItem, items_or_none
from rasm.editors.layout.containers import gridded
from rasm.editors.layout.controls import MemberControl
from rasm.editors.layout.members import At, Member
from rasm.editors.layout.presets import Listing, StoreCommand
from rasm.editors.layout.rows import ConditionalRow, RowDraw
from rasm.records.faults import Outcome
from rasm.records.names import label

# --- [TYPES] ----------------------------------------------------------------------------


class GalleryScale(TypedDict, total=False):
    """Native preview scale in the row and in the selection popup."""

    scale: float
    scale_popup: float


class Gallery(MemberControl, frozen=True, kw_only=True):
    """Enum of preview icons drawn through `template_icon_view` in the value cell beside the enum's name."""

    show_labels: bool = True
    sizes: GalleryScale | None = None

    @override
    def draw_member(self, layout: bpy.types.UILayout, member: Descriptor, at: At, /) -> None:
        """Draws the located enum's icons in the value cell under its name in the label cell."""
        value = gridded(member.prop.name, layout, text_ctxt=member.prop.translation_context)
        value.template_icon_view(*at, show_labels=self.show_labels, **(self.sizes or {}))


class PresetPick(bpy.types.PropertyGroup):
    """Preset a gallery shows by its stem, each gallery declaring the enum of its own presets in a subclass."""

    picked: Annotated[str, bpy.props.StringProperty(name="Picked", description="Stem of the preset the gallery shows", options={"HIDDEN"})]
    preset: str


class PresetGallery[T: msgspec.Struct](ConditionalRow, frozen=True, kw_only=True, dict=True):
    """Listing presets as a gallery of preview icons backed by the listing's cached preset index."""

    listing: Listing[T]
    tile: Callable[[Addon, bpy.types.Context | None, T], Option[int]]

    @cached_property
    def attachment(self) -> Attachment[PresetPick]:
        """Window manager pick of the shown preset, its items read from the cached listing catalog."""
        key = self.listing.preset.key
        named = label(key)
        form: type[PresetPick] = type(
            f"Pick_{key}", (PresetPick,), {"__doc__": f"{named} preset the gallery shows", "__annotations__": {"preset": bpy.props.EnumProperty(name=named, description="Preset to apply", items=())}}
        )
        return Attachment(key=f"{key}_pick", form=form, owner=bpy.types.WindowManager, callbacks=self.picking)

    def presets(self, addon: Addon, context: bpy.types.Context | None) -> tuple[IconedItem, ...]:
        """Item rows of the cached presets that load, each under its preview icon over the context."""
        return tuple(
            (stem, name, description, self.tile(addon, context, value).default_value(0), number)
            for (stem, name, description, _, number), found, _ in self.listing.catalog(addon)
            for value in found.to_option().to_list()
        )

    def stem_numbers(self, addon: Addon) -> tuple[tuple[str, int], ...]:
        """Returns cached `(stem, enum_number)` pairs without re-invoking tile preview lookups."""
        return tuple((stem, number) for (stem, _, _, _, number), found, _ in self.listing.catalog(addon) if found.is_ok())

    def pick(self, addon: Addon, owner: PresetPick) -> int:
        """Returns the gallery value of the picked preset from the cached stem index."""
        pairs = self.stem_numbers(addon)
        return next((number for stem, number in pairs if owner.picked == stem), pairs[0][1] if pairs else 0)

    @contextmanager
    def picking(self, addon: Addon) -> Generator[Mapping[str, PropertyCallbacks[PresetPick]]]:
        """Yields the pick's item, read, and write callbacks while the deferred apply each pick queues stands."""
        title = self.listing.commands[StoreCommand.APPLY].title

        def applied(stem: str) -> Outcome[Option[str]]:
            return self.listing.preset.loaded(addon, stem).bind(partial(self.listing.applied, bpy.context)).map(lambda answer: Some(title) if isinstance(answer, Finished) else NOTHING)

        def picked(owner: PresetPick, value: int) -> None:
            def applied_pick(stem: str) -> None:
                owner.picked = stem
                deferred(stem)

            seq.iter(applied_pick)(stem for stem, number in self.stem_numbers(addon) if number == value)

        with addon.scheduler.deferred(applied) as deferred:
            yield {"preset": PropertyCallbacks(items=lambda _owner, context: items_or_none(self.presets(addon, context)), get=partial(self.pick, addon), set=picked)}

    def declarations(self, addon: Addon, /) -> Declarations:
        """Acquires the pick and its preset catalog scope."""
        return (*self.listing.catalog_acquisitions(addon), self.attachment)

    def drawn(self, addon: Addon, /) -> Outcome[RowDraw]:
        """Realizes the gallery over the pick."""
        return Gallery(target=Member(root=self.attachment, path=("preset",))).drawn(addon)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Gallery", "GalleryScale", "PresetGallery", "PresetPick"]
