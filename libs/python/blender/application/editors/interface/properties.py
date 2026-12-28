"""Draw properties through Blender's own controls."""

from collections.abc import Callable, Mapping
from functools import partial
from itertools import chain
from pathlib import Path
from typing import Final, Literal, TypedDict, Unpack

import bpy
from expression import Ok, option, Some
from expression.collections import seq

from rasm.addons.commands.operators import Draw
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import acquired_rows, Acquisitions, Declaration
from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.ids.scopes import Scoped
from rasm.datablocks.rna.definitions import annotated
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, owning_id, rna_definition, RnaOwner
from rasm.editors.icons import Icon, icon_declarations
from rasm.editors.interface.data_paths import DataPath, Finder, mixed_label, OwnerLookup
from rasm.editors.interface.items import Content, drawing, IconKeywords, LayoutIcon
from rasm.records.faults import accumulated, combined, Outcome

# --- [TYPES] ----------------------------------------------------------------------------

type Control = Callable[[bpy.types.UILayout, RnaOwner, str, Identity], None]


class LabelKeywords(TypedDict, total=False):
    """Text arguments every labeled layout function takes, the function's own text while `text` is left out."""

    text: str
    text_ctxt: str
    translate: bool


class NativeOptions(TypedDict, total=False):
    """Options of `UILayout.prop` besides its text, icon and array index."""

    emboss: bool
    event: bool
    expand: bool
    full_event: bool
    icon_only: bool
    invert_checkbox: bool
    placeholder: str
    slider: bool
    text_align: Literal["LEFT", "RIGHT"]
    toggle: int


class PropertyOptions(NativeOptions, total=False):
    """Options `properties` gives every row."""

    icon: Icon
    scope: Scoped
    text: str
    text_ctxt: str
    translate: bool


class Property:
    """Property drawn as Blender's control for its type, a search over other items, or the control `draw` places.

    `scope` marks the label as mixed while its owners hold different values.
    """

    __slots__ = ("_required", "draw", "icon", "label", "options", "path", "scope", "search")

    def __init__(
        self,
        path: DataPath,
        /,
        *,
        text: str | None = None,
        text_ctxt: str = "",
        translate: bool = True,
        icon: Icon | None = None,
        search: DataPath | None = None,
        draw: Control | None = None,
        scope: Scoped | None = None,
        prerequisites: tuple[Declaration, ...] = (),
        **options: Unpack[NativeOptions],
    ) -> None:
        """State the property and how its control looks. `prerequisites` registers operators `draw` names."""
        self.path: Final = path
        self.label: Final = label_keywords(text, text_ctxt, translate=translate)
        self.icon: Final = icon
        self.search: Final = search
        self.draw: Final = draw
        self.scope: Final = scope
        self.options: Final = options
        self._required: Final = prerequisites

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attached forms, icons and operators the control reads."""
        return (*self.path.prerequisites, *(self.search.prerequisites if self.search is not None else ()), *icon_declarations(option.of_optional(self.icon)), *self._required)

    def drawn(self, identity: Identity, /) -> Outcome[Draw[BpyStruct]]:
        """Resolves the property, the searched items and the icon once."""
        items: Outcome[Finder | None] = Ok(None) if self.search is None else self.search.finder(identity)
        return combined(self.path.finder(identity), items, LayoutIcon.of(identity, self.icon)).map(lambda find, listed, icon: partial(self._shown, find, listed, icon))

    def _shown(self, find: Finder, items: Finder | None, icon: LayoutIcon, layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, identity: Identity) -> None:
        match find(context, data):
            case Some((descriptor, owner)):
                name = descriptor.prop.identifier
                label = self._labelled(descriptor, context, identity)
                if self.draw is not None:
                    self.draw(layout, owner, name, identity)
                elif items is not None:
                    seq.iter(lambda found: layout.prop_search(owner, name, found[1], found[0].prop.identifier, **label, **icon.named))(items(context, data).to_list())
                else:
                    layout.prop(owner, name, index=descriptor.array_index.default_value(-1), **label, **self.options, **self._iconed(icon, descriptor, owner, layout, context))
            case _:
                pass

    def _labelled(self, descriptor: Descriptor, context: bpy.types.Context, identity: Identity, /) -> LabelKeywords:
        owners = () if self.scope is None else identity.telemetry.settled(self.scope.owners(context)).default_value(())
        mixed = mixed_label(descriptor, owners)
        return self.label if mixed is None else {"text": mixed, "translate": False}

    def _iconed(self, icon: LayoutIcon, descriptor: Descriptor, owner: RnaOwner, layout: bpy.types.UILayout, context: bpy.types.Context, /) -> IconKeywords:
        options = self.options
        match descriptor.prop:
            case _ if not isinstance(self.icon, Path):
                return icon.keywords(layout, context)
            case bpy.types.BoolProperty(array_length=length):
                pressed = length == 0 and bool(descriptor.read(owner)) != options.get("invert_checkbox", False)
                return icon.keywords(layout, context, lambda ui: ui.wcol_toggle, selected=pressed)
            case bpy.types.EnumProperty():
                return icon.keywords(layout, context, (lambda ui: ui.wcol_radio) if options.get("expand", False) else (lambda ui: ui.wcol_menu))
            case bpy.types.IntProperty() | bpy.types.FloatProperty():
                return icon.keywords(layout, context, (lambda ui: ui.wcol_numslider) if options.get("slider", False) else (lambda ui: ui.wcol_num))
            case bpy.types.StringProperty() | bpy.types.PointerProperty():
                return icon.keywords(layout, context, lambda ui: ui.wcol_text)
            case _:
                return icon.keywords(layout, context)


class Tabs:
    """Enum drawn as a row of tabs over the items its current value names."""

    __slots__ = ("icon_only", "pages", "path")

    def __init__(self, path: DataPath, pages: Mapping[str, tuple[Content, ...]], /, *, icon_only: bool = False) -> None:
        """State the enum and the items of each of its identifiers."""
        self.path: Final = path
        self.pages: Final = pages
        self.icon_only: Final = icon_only

    def acquisitions(self, _identity: Identity, /) -> Acquisitions:
        """Acquires the enum's form and what every page reaches."""
        return acquired_rows((self.path, *chain.from_iterable(self.pages.values())))

    def drawn(self, identity: Identity, /) -> Outcome[Draw[BpyStruct]]:
        """Realizes every page once, drawing the current one."""
        pages = accumulated(drawing(identity, items) for items in self.pages.values()).map(lambda draws: dict(zip(self.pages, draws, strict=True)))

        def shown(find: Finder, draws: Mapping[str, Draw[BpyStruct]], layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, held: Identity) -> None:
            match find(context, data):
                case Some((descriptor, owner)):
                    name = descriptor.prop.identifier
                    layout.row(align=True).prop(owner, name, expand=True, icon_only=self.icon_only)
                    if (draw := draws.get(getattr(owner, name))) is not None:
                        draw(layout, context, data, held)
                case _:
                    pass

        return combined(self.path.finder(identity), pages).map(lambda find, draws: partial(shown, find, draws))


# --- [OPERATIONS] -----------------------------------------------------------------------


def properties(root: type[BpyStruct] | Attachment, /, *names: str, owner: OwnerLookup | None = None, **options: Unpack[PropertyOptions]) -> tuple[Property, ...]:
    """Returns a property per name, every visible property the form declares while none is named."""
    form = root.form if isinstance(root, Attachment) else root
    declared = (name for name, definition in annotated(form).items() if "HIDDEN" not in definition.keywords.get("options", ()))
    return tuple(Property(DataPath(root, name, owner=owner), **options) for name in names or declared)


def label_keywords(text: str | None, text_ctxt: str, /, *, translate: bool) -> LabelKeywords:
    """Returns text arguments, leaving out a text the layout function supplies."""
    return {"text_ctxt": text_ctxt, "translate": translate} if text is None else {"text": text, "text_ctxt": text_ctxt, "translate": translate}


# --- [CELLS]


def value_columns(layout: bpy.types.UILayout, /) -> tuple[bpy.types.UILayout, bpy.types.UILayout]:
    """Opens the label column and the value row Blender splits a property into, keeping the width of the keyframe button."""
    line = layout.row(align=True)
    halves = line.split(factor=layout.property_split_factor, align=True)
    names, values = halves.column(align=True), halves.row(align=True)
    values.use_property_split = values.use_property_decorate = False
    if layout.use_property_decorate:
        line.label(text="", icon="BLANK1")
    return names, values


def value_cell(layout: bpy.types.UILayout, text: str, /, *, text_ctxt: str = "") -> bpy.types.UILayout:
    """Draws text in the label column and returns the value row, for a control that draws no label."""
    names, values = value_columns(layout)
    names.alignment = "RIGHT"
    names.label(text=text, text_ctxt=text_ctxt)
    return values


# --- [CONTROLS]


def icon_view(layout: bpy.types.UILayout, data: RnaOwner, name: str, _identity: Identity, /, *, show_labels: bool = True, scale: float = 6.0, scale_popup: float = 5.0) -> None:
    """Draws an enum of preview icons as a gallery beside its name."""
    prop = rna_definition(data).properties[name]
    value_cell(layout, prop.name, text_ctxt=prop.translation_context).template_icon_view(data, name, show_labels=show_labels, scale=scale, scale_popup=scale_popup)


def id_preview(
    layout: bpy.types.UILayout,
    data: RnaOwner,
    name: str,
    _identity: Identity,
    /,
    *,
    show_buttons: bool = True,
    parent: bpy.types.ID | None = None,
    slot: bpy.types.TextureSlot | None = None,
    preview_id: str = "",
    icon_scale: float = 1.0,
) -> None:
    """Draws the data-block a pointer holds, shaded where Blender renders a preview of its type and as its stored preview elsewhere."""
    match getattr(data, name):
        case bpy.types.Material() | bpy.types.Texture() | bpy.types.World() | bpy.types.Light() | bpy.types.FreestyleLineStyle() as block:
            layout.template_preview(block, show_buttons=show_buttons, parent=parent, slot=slot, preview_id=preview_id)
        case bpy.types.ID() as block:
            seq.iter(lambda preview: layout.template_icon(preview.icon_id, scale=icon_scale))(option.of_optional(block.preview_ensure()).to_list())
        case _:
            pass


def image_settings(layout: bpy.types.UILayout, data: RnaOwner, name: str, _identity: Identity, /, *, color_management: bool = False) -> None:
    """Draws an image format with its views while the scene renders more than one."""
    match getattr(data, name):
        case bpy.types.ImageFormatSettings() as settings:
            layout.template_image_settings(settings, color_management=color_management)
            if owning_id(settings, bpy.types.Scene).filter(lambda scene: scene.render.use_multiview).is_some():
                layout.template_image_views(settings)
        case _:
            pass


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Property", "Tabs", "icon_view", "id_preview", "image_settings", "properties", "value_cell"]
