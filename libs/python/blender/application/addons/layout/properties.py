"""Find properties of an extension's settings and of Blender's data, and draw them through Blender's own controls."""

from collections.abc import Callable, Mapping
from dataclasses import dataclass, KW_ONLY
from functools import partial
from itertools import chain
from pathlib import Path
from types import MappingProxyType
from typing import Final, Literal, overload, TypedDict, Unpack

import bpy
from expression import Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch

from rasm.addons.addon import Addon
from rasm.addons.icons import Icon, icon_declarations
from rasm.addons.layout.items import Content, drawing, IconKeywords, LayoutIcon
from rasm.addons.operators.operator import Draw
from rasm.addons.registration.declarations import Declaration, Declarations, declared_by
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import property_definitions
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.ids.scopes import Scoped
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import joined
from rasm.datablocks.rna.structs import BpyStruct, owning_id, rna_definition, RnaOwner
from rasm.records.faults import combined, Outcome

# --- [TYPES] ----------------------------------------------------------------------------

type Control = Callable[[bpy.types.UILayout, RnaOwner, str, Addon], None]
type Finder = Callable[[bpy.types.Context, BpyStruct], Option[tuple[Descriptor, RnaOwner]]]
type OwnerLookup = Callable[[Addon, bpy.types.Context], Option[BpyStruct]]
type Place = tuple[RnaOwner, str]

# --- [PATHS]


@dataclass(frozen=True, slots=True)
class ResolvedPath[P: bpy.types.Property = bpy.types.Property]:
    """Property definition a data path leads to for one extension."""

    descriptor: Descriptor[P]
    addon: Addon
    owner: OwnerLookup | None

    @property
    def own(self) -> type[RnaOwner] | None:
        """Type whose drawn data holds the property itself, with nothing left to look up, where the path has no steps before it."""
        root = self.descriptor.root
        return root if self.owner is None and not self.descriptor.owner and issubclass(root, bpy.types.ID | bpy.types.PropertyGroup) else None

    def at(self, context: bpy.types.Context, data: BpyStruct) -> Option[Place]:
        """Returns the live struct holding the property and the property's name."""
        found = self.descriptor.owner_of(context, Some(data)) if self.owner is None else self.owner(self.addon, context).bind(self.descriptor.owner_of)
        return found.map(lambda held: (held, self.descriptor.prop.identifier))


@dataclass(frozen=True, slots=True)
class DataPath:
    """Property by its data path from a Blender type or an attached form.

    The drawn data is the root when it has that type, otherwise the context member of that type is. `owner` finds the root where neither holds it.
    """

    root: type[BpyStruct] | Attachment
    path: str
    _: KW_ONLY
    owner: OwnerLookup | None = None

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attached form the path starts at."""
        return (self.root,) if isinstance(self.root, Attachment) else ()

    @overload
    def resolved(self, addon: Addon, /) -> Outcome[ResolvedPath]: ...
    @overload
    def resolved[P: bpy.types.Property](self, addon: Addon, kind: type[P], /) -> Outcome[ResolvedPath[P]]: ...
    def resolved(self, addon: Addon, kind: type[bpy.types.Property] = bpy.types.Property, /) -> Outcome[ResolvedPath]:
        """Reads the definition from the root type, refusing a property of another kind."""
        return self._rooted(addon).bind(lambda found: Descriptor.resolve(*found, kind)).map(lambda descriptor: ResolvedPath(descriptor, addon, self.owner))

    def finder(self, addon: Addon, /) -> Outcome[Finder]:
        """Returns the lookup of the definition and its live owner each redraw, logging a refusal.

        A definition the root type lacks is read from the root `owner` finds.
        """
        owner, resolved = self.owner, self.resolved(addon)

        def fixed(found: ResolvedPath) -> Finder:
            own = found.own
            return lambda context, data: Some((found.descriptor, data)) if type(data) is own else found.at(context, data).map(lambda place: (found.descriptor, place[0]))

        def live(lookup: OwnerLookup, path: str) -> Finder:
            def located(root: BpyStruct) -> Option[tuple[Descriptor, RnaOwner]]:
                return addon.log.to_option(Descriptor.located(root, path)).bind(lambda pair: pair[1].owner_of(root).map(lambda held: (pair[1], held)))

            return lambda context, _data: lookup(addon, context).bind(located)

        if owner is None or resolved.is_ok():
            return resolved.map(fixed)
        return self._rooted(addon).map(lambda found: live(owner, found[1]))

    def _rooted(self, addon: Addon, /) -> Outcome[tuple[type[BpyStruct], str]]:
        match self.root:
            case Attachment() as attachment:
                return attachment.bound(addon).map(lambda attached: (attached.owner, joined(attached.name, self.path)))
            case root:
                return Ok((root, self.path))


# --- [CONTROLS]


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

    `scope` marks the label as mixed while its owners hold different values. `pages` draws items under an enum for the identifier it holds, as tabs with `expand`.
    """

    __slots__ = ("_required", "draw", "icon", "label", "options", "pages", "path", "scope", "search")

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
        pages: Mapping[str, tuple[Content, ...]] = MappingProxyType({}),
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
        self.pages: Final = pages
        self.options: Final = options
        self._required: Final = prerequisites

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attached forms, icons and operators the control reads."""
        return (*self.path.prerequisites, *(self.search.prerequisites if self.search is not None else ()), *icon_declarations(option.of_optional(self.icon)), *self._required)

    def declarations(self, _addon: Addon, /) -> Declarations:
        """Acquires what every page reaches."""
        return declared_by(chain.from_iterable(self.pages.values()))

    def drawn(self, addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Resolves the property, the searched items, the icon and every page once."""
        items: Outcome[Finder | None] = Ok(None) if self.search is None else self.search.finder(addon)
        pages = {identifier: drawing(addon, page) for identifier, page in self.pages.items()}
        return combined(self.path.finder(addon), items, LayoutIcon.of(addon, self.icon)).map(lambda find, listed, icon: partial(self._shown, find, listed, icon, pages))

    def _shown(
        self, find: Finder, items: Finder | None, icon: LayoutIcon, pages: Mapping[str, Draw[BpyStruct]], layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon
    ) -> None:
        for descriptor, owner in find(context, data).to_list():
            prop, name = descriptor.prop, descriptor.prop.identifier
            label = self.label if self.scope is None else self._labelled(self.scope, descriptor, context, addon)
            place = layout.row(align=True) if pages else layout
            if self.draw is not None:
                self.draw(place, owner, name, addon)
            elif items is not None:
                seq.iter(lambda found: place.prop_search(owner, name, found[1], found[0].prop.identifier, **label, icon=icon.name))(items(context, data).to_list())
            elif isinstance(prop, bpy.types.PointerProperty) and (template := template_of(prop)) is not None:
                template(place, owner, name, addon)
            else:
                place.prop(owner, name, index=descriptor.array_index.default_value(-1), **label, **self.options, **self._iconed(icon, descriptor, owner, layout, context))
            if pages and (page := pages.get(getattr(owner, name))) is not None:
                page(layout, context, data, addon)

    def _labelled(self, scope: Scoped, descriptor: Descriptor, context: bpy.types.Context, addon: Addon, /) -> LabelKeywords:
        owners = addon.log.to_option(scope.owners(context)).default_value(())
        return self.label if held_alike(descriptor, owners) else {"text": setting_label(descriptor, owners), "translate": False}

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


# --- [OPERATIONS] -----------------------------------------------------------------------


def properties(root: type[BpyStruct] | Attachment, /, *names: str, owner: OwnerLookup | None = None, **options: Unpack[PropertyOptions]) -> tuple[Property, ...]:
    """Returns a property per name, every visible property the form declares while none is named."""
    form = root.form if isinstance(root, Attachment) else root
    declared = (name for name, definition in property_definitions(form).items() if "HIDDEN" not in definition.keywords.get("options", ()))
    return tuple(Property(DataPath(root, name, owner=owner), **options) for name in names or declared)


# --- [LABELS]


def label_keywords(text: str | None, text_ctxt: str, /, *, translate: bool) -> LabelKeywords:
    """Returns text arguments, leaving out a text the layout function supplies."""
    return {"text_ctxt": text_ctxt, "translate": translate} if text is None else {"text": text, "text_ctxt": text_ctxt, "translate": translate}


def held_alike(setting: Descriptor, owners: tuple[BpyStruct, ...], /) -> bool:
    """Whether every owner holds the same value of a setting, or none has it."""
    held = tuple(setting.owner_of(owner).map(setting.read) for owner in owners)
    return all(first.map2(setting.equal, other).default_value(first.is_none() and other.is_none()) for first in held[:1] for other in held[1:])


def setting_label(setting: Descriptor, owners: tuple[BpyStruct, ...], /) -> str:
    """Returns the translated name of a setting, marked as mixed while the owners hold different values."""
    name = bpy.app.translations.pgettext_iface(setting.prop.name, setting.prop.translation_context)
    return name if held_alike(setting, owners) else f"{name} —"


def owner_key(struct: RnaOwner, /) -> str:
    """Returns text naming a live struct by its data-block and data path, the same after an undo and in every session that opens the file."""
    match struct:
        case bpy.types.bpy_prop_collection(data=bpy.types.bpy_struct() as holder):
            return owner_key(holder)
        case bpy.types.bpy_struct(id_data=block):
            kind = rna_definition(struct if block is None else block).identifier
            path = "" if struct == block else catch(struct.path_from_id, exception=ValueError)().default_value(rna_definition(struct).identifier)
            return repr((kind, None if block is None else IdName.of(block), path))
        case _:
            raise TypeError(struct)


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


def icon_view(layout: bpy.types.UILayout, data: RnaOwner, name: str, _addon: Addon, /, *, show_labels: bool = True, scale: float = 6.0, scale_popup: float = 5.0) -> None:
    """Draws an enum of preview icons as a gallery beside its name."""
    prop = rna_definition(data).properties[name]
    value_cell(layout, prop.name, text_ctxt=prop.translation_context).template_icon_view(data, name, show_labels=show_labels, scale=scale, scale_popup=scale_popup)


def id_preview(
    layout: bpy.types.UILayout,
    data: RnaOwner,
    name: str,
    _addon: Addon,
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


def template_of(prop: bpy.types.PointerProperty, /) -> Control | None:
    """Returns the template Blender draws a pointer to settings of its own through, nothing where it has none."""
    return next((control for kind, control in TEMPLATES.items() if isinstance(prop.fixed_type, kind)), None)


def _image_settings(layout: bpy.types.UILayout, data: RnaOwner, name: str, _addon: Addon, /) -> None:
    settings: bpy.types.ImageFormatSettings = getattr(data, name)
    layout.template_image_settings(settings, color_management=False)
    if owning_id(settings, bpy.types.Scene).filter(lambda scene: scene.render.use_multiview).is_some():
        layout.template_image_views(settings)


# --- [COMPOSITION] ----------------------------------------------------------------------

CURVES: Final[Mapping[type[BpyStruct], Control]] = MappingProxyType({
    bpy.types.CurveMapping: lambda layout, data, name, _addon: layout.template_curve_mapping(data, name),
    bpy.types.CurveProfile: lambda layout, data, name, _addon: layout.template_curveprofile(data, name),
    bpy.types.ColorRamp: lambda layout, data, name, _addon: layout.template_color_ramp(data, name),
})
TEMPLATES: Final[Mapping[type[BpyStruct], Control]] = MappingProxyType({**CURVES, bpy.types.ImageFormatSettings: _image_settings})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DataPath", "Property", "icon_view", "id_preview", "properties", "value_cell"]
