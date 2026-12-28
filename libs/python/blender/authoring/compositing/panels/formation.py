"""The looks of the color configuration as pictures, one of which the view that forms a scene applies."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager
from functools import cached_property, partial
from typing import Annotated, Final

import bpy
from expression import NOTHING, Option, Some
import msgspec
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.layout.properties import DataPath, icon_view, Property
from rasm.addons.registration.declarations import Declarations
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import PropertyCallbacks
from rasm.compositing.effects.color.display import current_view, displays, reformed, ViewTransform
from rasm.compositing.effects.declaration import Entry
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items, EnumItem
from rasm.datablocks.rna.structs import BpyStruct, owning_id
from rasm.image_data.color import display_view, NO_LOOK
from rasm.nodes.interfaces.controls import item_key
from rasm.rasters.color.viewing import DisplayView
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier

# --- [VALUES] ---------------------------------------------------------------------------

LOOK: Final = Descriptor(root=bpy.types.ColorManagedViewSettings, prop=bpy.types.ColorManagedViewSettings.bl_rna.properties["look"])

# --- [TYPES] ----------------------------------------------------------------------------


class FormationLook(bpy.types.PropertyGroup):
    """Look applied ahead of the active display transform."""

    look: Annotated[str, bpy.props.EnumProperty(name="Look", description="Look the formation's view applies ahead of its transform", items=())]


class FormationLooks(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Gallery of the configuration's looks, each drawn by `tile` over the picture of the scene.

    A pick goes to the first effect that forms the picture, or to the scene's own view without one.
    """

    tile: Callable[[Addon, bpy.types.Scene, Identifier, Entry], Option[int]]

    @cached_property
    def picked(self) -> Attachment[FormationLook]:
        """Look of each scene, read from the view that forms it."""
        return Attachment(key="formation_look", form=FormationLook, owner=bpy.types.Scene, callbacks=self._callbacks)

    @property
    def gallery(self) -> Property:
        """The looks as pictures."""
        return Property(DataPath(self.picked, LOOK.prop.identifier), draw=icon_view)

    def declarations(self, _addon: Addon, /) -> Declarations:
        """Returns the look of each scene."""
        return (self.picked,)

    # --- [CHOICES]

    @staticmethod
    def _settings(addon: Addon, scene: bpy.types.Scene, /) -> bpy.types.ColorManagedViewSettings:
        return next((node.view_settings for _, node in displays(addon, scene)), scene.view_settings)

    def _named(self, addon: Addon, scene: bpy.types.Scene, /) -> tuple[tuple[str, str, str, str, int], ...]:
        settings, member = self._settings(addon, scene), LOOK.prop.identifier
        names = dict.fromkeys((NO_LOOK, *PyOpenColorIO.GetCurrentConfig().getLookNames()))
        return enum_items((name, title, bpy.types.UILayout.enum_item_description(settings, member, name)) for name in names if (title := bpy.types.UILayout.enum_item_name(settings, member, name)))

    def _offered(self, addon: Addon, owner: BpyStruct, _context: bpy.types.Context | None) -> tuple[EnumItem[int], ...]:
        def pictured(scene: bpy.types.Scene) -> tuple[EnumItem[int], ...]:
            view = current_view(addon, scene).default_with(lambda _: display_view(scene))
            entries = ((item, Entry(ViewTransform(display_view=_with_look(item[0], view)))) for item in self._named(addon, scene))
            return tuple((name, title, about, self.tile(addon, scene, item_key(self.picked.key, name), entry).default_value(0), number) for (name, title, about, _, number), entry in entries)

        return owning_id(owner, bpy.types.Scene).map(pictured).default_value(())

    def _current(self, addon: Addon, owner: BpyStruct) -> int:
        def number(scene: bpy.types.Scene) -> int:
            shown = self._settings(addon, scene).look
            return next((number for name, *_, number in self._named(addon, scene) if name == shown), 0)

        return owning_id(owner, bpy.types.Scene).map(number).default_value(0)

    @contextmanager
    def _callbacks(self, addon: Addon) -> Generator[Mapping[str, PropertyCallbacks[FormationLook]]]:
        def give(handle: IdReference[bpy.types.Scene], look: str) -> Outcome[Option[str]]:
            def given(scene: bpy.types.Scene) -> Outcome[bool]:
                return reformed(addon, scene, partial(_with_look, look), lambda: LOOK.write(scene.view_settings, look).map(lambda prior: prior.is_some()))

            return handle.resolve().bind(given).map(lambda wrote: Some(f"Look {look}") if wrote else NOTHING)

        with addon.scheduler.deferred(give) as defer:

            def pick(owner: BpyStruct, value: int) -> None:
                for scene in owning_id(owner, bpy.types.Scene).to_list():
                    for look in (name for name, *_, number in self._named(addon, scene) if number == value):
                        defer(IdReference.of(scene), look)

            yield {LOOK.prop.identifier: PropertyCallbacks[FormationLook](items=partial(self._offered, addon), get=partial(self._current, addon), set=pick)}


# --- [OPERATIONS] -----------------------------------------------------------------------


def _with_look(name: str, view: DisplayView) -> DisplayView:
    return msgspec.structs.replace(view, looks_override=None if name == NO_LOOK else name)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FormationLooks"]
