"""Render sets, members, category sync, conversion between copied scenes and view layers, PEP 695 effect setups, and setting/entry locks."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager, ExitStack, nullcontext
from enum import auto, Enum
from functools import cached_property, partial
from itertools import chain, starmap
from types import GenericAlias, MappingProxyType
from typing import Annotated, ClassVar, Final, Protocol, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
from typing_extensions import TypeForm

from rasm.records import accumulated, combined, content_hash, Fault, joined, label, Name, Outcome, paired, Reason, Reparametrized, transfer

from ...commands.invocations import Popup, Suppressible
from ...commands.operators import Answer, answered, BoundBody, Call, confirmed, Done, Empty, Operator, Placement, PopupKind, PopupTarget, tallied, Unchanged
from ...data.ids.ownership import Mark, Ownership, Saved
from ...data.lifecycle.events import updated
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, DepsgraphHandler, Registrable, Resource
from ...data.rna.descriptors import Descriptor, Value, written
from ...data.rna.paths import parsed_path, rna, RnaPath, rooted, Struct
from ...data.rna.properties import enum_choices
from ...data.rna.restoration import BeforeAfter
from ...data.rna.snapshots import Applied, assigned, Snapshot, SNAPSHOT_DECODER
from ...errors import HostReason
from ...nodes.interface import interface_sockets
from ...settings.attachments import Attached, Attachment, Recovery, Stored, TextRecord
from ...settings.presets import Preset
from ...ui.elements.menus import Dropdown, Menu, PresetMenu
from ...ui.layout.lists import ItemList
from ...ui.layout.members import Member
from ...ui.layout.rows import ConditionalRow, Layout, Opens, operator_button, OperatorButton, Property, RowContent, RowDraw
from ...ui.layout.sections import Section
from ...ui.layout.tables import SettingsTable
from ...ui.layout.templates import PresetGallery
from ...ui.layout.values import Captured, Listing, menu_key
from ..compositor.catalog import OfferedEffects
from ..compositor.color_ops import COLOR_INPUT
from ..compositor.effects import CompositorRecord, Enabled, Entry, keyed
from ..compositor.recipes import applied, projected, recorded, Valued
from ..layers.passes import layer_of, used
from .execution import samples

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Owner = bpy.types.Scene | bpy.types.ViewLayer
type Toggle[K] = Callable[[K, bpy.types.UILayout, Struct, bpy.types.Context], None]


class Form(Enum):
    """Render set form."""

    LAYERS = auto()
    COPIES = auto()


class Capture[C: msgspec.Struct](Protocol):
    """What a render set captures from a member scene, writes back as a setup, and draws above its member lists."""

    @property
    def preset(self) -> Preset[C]:
        """Setup presets of the record a capture decodes as."""
        ...

    def captured(self, members: "Members", scene: bpy.types.Scene, /) -> Outcome[C]:
        """Captures a member scene."""
        ...

    def projected(self, members: "Members", scene: bpy.types.Scene, recipe: C, current: C, /) -> Outcome[tuple[C, C]]:
        """Returns the sparse writes and the projected capture of a recipe over a scene's current capture, its locks kept."""
        ...

    def applied(self, members: "Members", scene: bpy.types.Scene, sparse: C, /) -> Outcome[None]:
        """Writes sparse values to a member scene."""
        ...

    def rows(self, members: "Members", scope: "SetupScope[C]", /) -> tuple[RowContent, ...]:
        """Rows drawn above the member lists."""
        ...


# --- [CONSTANTS] ------------------------------------------------------------------------

KEY: Final[Key] = "render_sets"
OWNERSHIP: Final = Ownership(kind=bpy.types.Scene, key="render_set", saved=Saved.ALWAYS, single=False)
WHOLE: Final[Key] = ""
SCENE_HOLDER: Final = ""

# --- [MODELS] ---------------------------------------------------------------------------


class Sets(bpy.types.PropertyGroup):
    """File render set settings."""

    form: Annotated[str, bpy.props.EnumProperty(name="Render Sets", description="Copied scenes or view layers of one scene", items=enum_choices(Form), default=Form.LAYERS.name)]
    across: Annotated[bool, bpy.props.BoolProperty(name="Edit Across", description="Copy category edits to unlocked members")]


class Membership(bpy.types.PropertyGroup):
    """Sync lock of a member view layer, the host's `use` its render inclusion."""

    locked: Annotated[bool, bpy.props.BoolProperty(name="Locked")]


class SceneMembership(Membership):
    """Sync lock and render inclusion of a member scene."""

    rendered: Annotated[bool, bpy.props.BoolProperty(name="Render", default=True)]


class Converting(bpy.types.PropertyGroup):
    """Target form of render set conversion."""

    form: Annotated[str, bpy.props.EnumProperty(name="Render Sets", items=enum_choices(Form), default=Form.COPIES.name)]


class LockRequest(bpy.types.PropertyGroup):
    """Lock key a lock button toggles on the holder it drew, as the text the host button shows."""

    key: Annotated[str, bpy.props.StringProperty(name="Key", description="Lock key the button toggles")]


class Category(msgspec.Struct, frozen=True, kw_only=True):
    """Settings of one category on a scene or its view layers, each a typed path or a path the host states as text."""

    key: Key
    settings: tuple[RnaPath | str, ...]
    root: type[bpy.types.Scene] | type[bpy.types.ViewLayer] = bpy.types.Scene

    @property
    def title(self) -> str:
        """Display name of category key."""
        return label(self.key)

    @property
    def preset(self) -> Preset[Snapshot]:
        """Preset of the category's settings."""
        return Preset(key=self.key, decoder=SNAPSHOT_DECODER)


class CategorySettings(msgspec.Struct, frozen=True, kw_only=True):
    """Category settings of one scene and of each of its view layers."""

    scene: Snapshot
    layers: Mapping[str, Snapshot]


class EffectSetup[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, kw_only=True):
    """Category settings of a scene and its view layers, and the compositor entries it holds by name in stack order."""

    settings: CategorySettings
    effects: Mapping[Name, Valued[Entry[R]]]


class Locks[K](msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Keys each holder of one scene keeps from setups, a holder named by its name in the scene, the scene itself by the empty name."""

    held: Mapping[str, frozenset[K]] = MappingProxyType({})

    def of(self, holder: str) -> frozenset[K]:
        """Locked keys of a holder."""
        return self.held.get(holder, frozenset())

    def toggled(self, holder: str, key: K) -> Self:
        """Locks with the key's lock on holder toggled."""
        return msgspec.structs.replace(self, held={**self.held, holder: self.of(holder) ^ {key}})

    def whole(self, key: K) -> frozenset[str]:
        """Holders locking `key`."""
        return frozenset(holder for holder, keys in self.held.items() if key in keys)


class Locking[K](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Per-scene locks of one key kind with their toggle command and button."""

    key: Key
    form: TypeForm[Locks[K]]
    text: Callable[[K], str]
    parsed: Callable[[str], Outcome[K]]

    @property
    def owner(self) -> Key:
        """Context pointer key a toggle button publishes its holder under."""
        return f"{self.key}_owner"

    @cached_property
    def operator(self) -> Operator[LockRequest]:
        """Toggle command keyed after the locks."""
        return Operator.of(LockRequest, named=Some(f"{self.key}_toggle"))(self.lock_toggle)

    def stored(self, identity: Identity) -> Stored[Locks[K]]:
        """Binds the per-scene lock store."""
        return Stored.keyed(identity, self.key, msgspec.msgpack.Decoder(self.form))

    def read(self, identity: Identity, scene: bpy.types.Scene) -> Outcome[Locks[K]]:
        """Reads a scene's locks, none before the first lock."""
        return locked_store(self.stored(identity), scene=scene)

    def lock_toggle(self, call: Call[LockRequest]) -> Outcome[Done]:
        """Toggles a key's lock on the holder its button drew, in the holder scene's lock store."""
        store, pointer = self.stored(call.identity), call.identity.identifier(self.owner)
        return joined(
            lambda scene, key: locked_store(store, scene=scene[0]).bind(lambda locks: store.write(scene[0], locks.toggled(scene[1], key))),
            held_owner(getattr(call.context, pointer, None)).to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member=pointer)),
            self.parsed(call.properties.key),
        ).map(lambda _: Done())

    def toggles(self, identity: Identity) -> Toggle[K]:
        """Binds the lock store once into the draw of any key's locked or unlocked toggle on the drawn holder."""

        def toggle(name: str, store: Stored[Locks[K]], key: K, layout: bpy.types.UILayout, holder: Struct, _context: bpy.types.Context) -> None:
            request = Placement(self.operator, {"key": self.text(key)})

            def shown_button(scene: bpy.types.Scene, held: str) -> None:
                identity.telemetry.faulted(
                    locked_store(store, scene=scene).bind(
                        lambda locks: operator_button(layout, identity, request, {"text": "", "emboss": False, "icon": "LOCKED" if key in locks.of(held) else "UNLOCKED"})
                    )
                )

            layout.context_pointer_set(name, holder)
            seq.iter(lambda draw: draw())(partial(shown_button, *found) for found in held_owner(holder).to_list())

        return partial(toggle, identity.identifier(self.owner), self.stored(identity))

    def drawn(self, key: K, identity: Identity) -> Outcome[RowDraw]:
        """Draws the toggle of a key's lock on the drawn holder."""
        return Ok(partial(self.toggles(identity), key))

    def row(self, key: K) -> RowContent:
        """Lock toggle of a key on the drawn holder with its command."""
        return Layout(builder=Some(lambda identity: self.drawn(key, identity).map(lambda draw: (draw,))), prerequisites=(self.operator,))


class EntryLocks(ConditionalRow, frozen=True, kw_only=True):
    """Closed panel over a drawn compositor entry listing its enable flags and visible inputs, each beside the toggle of its entry lock."""

    @staticmethod
    def acquisitions(_identity: Identity, /) -> Acquisitions:
        """Acquires the entry lock command."""
        return (ENTRY_LOCKS.operator,)

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Binds the entry lock store once into the panel draw."""
        return Ok(self.conditioned(partial(self.shown, identity, ENTRY_LOCKS.toggles(identity))))

    @staticmethod
    def shown(identity: Identity, toggle: Toggle[Key], layout: bpy.types.UILayout, holder: object, context: bpy.types.Context) -> None:
        """Draws one line per lockable key of the entry, inputs named under their panel."""

        def named(item: bpy.types.NodeTreeInterfaceSocket) -> str:
            match item.parent:
                case bpy.types.NodeTreeInterfacePanel(name=str(panel)) if panel:
                    return f"{panel} > {item.name}"
                case _:
                    return item.name

        def listed(entry: bpy.types.SceneCompositorEffect, group: bpy.types.NodeTree, sockets: Mapping[Key, str]) -> None:
            live = {item.identifier: item for item in interface_sockets(group)}
            lockable = (
                *((enabled.descriptor.prop.name, enabled.value) for enabled in Enabled),
                *((named(item), key) for key, identifier in sockets.items() if key != COLOR_INPUT.key for item in option.of_optional(live.get(identifier)).to_list() if not item.hide_in_modifier),
            )
            header, body = layout.panel(f"{entry.name}_{ENTRY_LOCKS.key}", default_closed=True)
            header.label(text=label(ENTRY_LOCKS.key))

            def row(panel: bpy.types.UILayout, item: tuple[str, Key]) -> None:
                name, key = item
                line = panel.row(align=True)
                line.label(text=name)
                toggle(key, line, entry, context)

            match body:
                case bpy.types.UILayout() as panel:
                    seq.iter(partial(row, panel))(lockable)
                case None:
                    pass

        match holder:
            case bpy.types.SceneCompositorEffect() as entry:
                identity.telemetry.faulted(keyed(identity, entry).map(lambda pair: listed(entry, *pair)))
            case _:
                pass


# --- [SERVICES] -------------------------------------------------------------------------


class Members(msgspec.Struct, frozen=True, kw_only=True):
    """Stores and resolved descriptors every set operation reads."""

    # --- [STATE]

    identity: Identity
    sets: Attached[Sets]
    scenes: Attached[SceneMembership]
    layers: Attached[Membership]
    categories: Mapping[Category, tuple[Descriptor, ...]]
    recovery: Recovery[BeforeAfter]

    # --- [MEMBERSHIP]

    def form(self, context: bpy.types.Context) -> Outcome[Form]:
        """Reads file render set form from window manager."""
        return rooted(bpy.types.WindowManager, context).map(lambda manager: Form[self.sets.struct(manager).form])

    def source(self, context: bpy.types.Context) -> Outcome[bpy.types.Scene]:
        """Returns marked source of active scene, else active scene."""

        def sourced(scene: bpy.types.Scene) -> bpy.types.Scene:
            match OWNERSHIP.marked(self.identity, scene).bind(lambda mark: mark.of).to_optional():
                case bpy.types.Scene() as source:
                    return source
                case _:
                    return scene

        return rooted(bpy.types.Scene, context).map(sourced)

    def copies(self, context: bpy.types.Context) -> Outcome[tuple[bpy.types.Scene, ...]]:
        """Returns source, then its member scenes in data order."""
        return self.source(context).map(lambda source: (source, *OWNERSHIP.serving(self.identity, source)))

    def member_scenes(self, context: bpy.types.Context) -> Outcome[tuple[bpy.types.Scene, ...]]:
        """Returns member scenes under copy form, else source scene."""
        return self.form(context).bind(lambda form: self.copies(context) if form is Form.COPIES else self.source(context).map(lambda scene: (scene,)))

    def members(self, context: bpy.types.Context) -> Outcome[tuple[Owner, ...]]:
        """Returns members of file form in list order."""

        def selected(form: Form) -> Outcome[tuple[Owner, ...]]:
            match form:
                case Form.COPIES:
                    return self.copies(context)
                case Form.LAYERS:
                    return self.source(context).map(lambda scene: tuple(scene.view_layers))

        return self.form(context).bind(selected)

    def membership(self, owner: Owner) -> Membership:
        """Returns the membership group of a member scene or view layer."""
        return self.scenes.struct(owner) if isinstance(owner, bpy.types.Scene) else self.layers.struct(owner)

    def unlocked[O: Owner](self, owners: Iterable[O]) -> tuple[O, ...]:
        """Returns unlocked owners in given order."""
        return tuple(owner for owner in owners if not self.membership(owner).locked)

    def rendered(self, context: bpy.types.Context) -> Outcome[tuple[tuple[bpy.types.Scene, Option[bpy.types.ViewLayer]], ...]]:
        """Returns dispatch scenes, paired with each used layer under layer form."""

        def dispatched(form: Form) -> Outcome[tuple[tuple[bpy.types.Scene, Option[bpy.types.ViewLayer]], ...]]:
            match form:
                case Form.COPIES:
                    return self.copies(context).map(lambda scenes: tuple((scene, NOTHING) for scene in scenes if self.scenes.struct(scene).rendered))
                case Form.LAYERS:
                    return self.source(context).map(lambda scene: tuple((scene, Some(layer)) for layer in used(scene)))

        return self.form(context).bind(dispatched)

    # --- [SETTINGS]

    def selected(self, root: type[bpy.types.Scene] | type[bpy.types.ViewLayer]) -> tuple[Descriptor, ...]:
        """Resolved settings of every category on root."""
        return tuple(descriptor for category, descriptors in self.categories.items() if category.root is root for descriptor in descriptors)

    def captured(self, category: Category, context: bpy.types.Context) -> Outcome[Snapshot]:
        """Captures category from source scene or its layer named like active one."""

        def origin(scene: bpy.types.Scene) -> Outcome[Owner]:
            match category.root, context.view_layer:
                case root, _ if root is bpy.types.Scene:
                    return Ok(scene)
                case _, bpy.types.ViewLayer(name=name):
                    return layer_of(scene, name)
                case _, None:
                    return Error(Fault.of(Reason.ABSENT, "bpy.context", member="view_layer"))

        return self.source(context).bind(origin).bind(lambda source: Snapshot.capture(source, Some(self.categories[category])))


class MemberScope(msgspec.Struct, frozen=True, kw_only=True):
    """Owners selected by set form and sync locks."""

    members: Members
    owner_type: type[bpy.types.Scene] | type[bpy.types.ViewLayer]
    unlocked: bool

    def owners(self, context: bpy.types.Context) -> Outcome[tuple[Owner, ...]]:
        """Returns owners of the member scenes, unlocked ones alone when `unlocked` is set."""
        return (
            self.members
            .form(context)
            .bind(
                lambda form: self.members.member_scenes(context).map(
                    lambda scenes: self.members.unlocked(scenes) if self.unlocked and (self.owner_type is bpy.types.Scene or form is Form.COPIES) else scenes
                )
            )
            .map(
                lambda scenes: (
                    tuple(layer for scene in scenes for layer in scene.view_layers if not self.unlocked or not self.members.membership(layer).locked)
                    if self.owner_type is bpy.types.ViewLayer
                    else scenes
                )
            )
        )


class EffectSetups(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Capture of category settings on a scene and its view layers with owned compositor entries, keeping setting and entry locks."""

    effects: OfferedEffects
    tile: Option[Callable[[Identity, bpy.types.Scene, Key, tuple[Valued[Entry], ...]], Option[int]]] = NOTHING

    @cached_property
    def preset(self) -> Preset[EffectSetup]:
        """Setup presets of the setup record over the offered effect records."""
        return Preset(key=KEY, decoder=msgspec.json.Decoder(GenericAlias(EffectSetup, (self.effects.form,))))

    def captured(self, members: Members, scene: bpy.types.Scene, /) -> Outcome[EffectSetup]:
        """Captures scene and view layer category settings and owned entries."""
        layers = members.selected(bpy.types.ViewLayer)
        return combined(
            lambda capture, layer_captures, effects: EffectSetup(settings=CategorySettings(scene=capture, layers=dict(layer_captures)), effects=effects),
            Snapshot.capture(scene, Some(members.selected(bpy.types.Scene))),
            accumulated(Snapshot.capture(layer, Some(layers)).map(lambda snapshot: (layer.name, snapshot)) for layer in scene.view_layers) if layers else Ok(()),
            recorded(self.effects, members.identity, scene),
        )

    @staticmethod
    def projected(members: Members, scene: bpy.types.Scene, recipe: EffectSetup, current: EffectSetup, /) -> Outcome[tuple[EffectSetup, EffectSetup]]:
        """Projects recipe settings over current ones on the scene and its unlocked view layers present in both, and recipe entries over current ones, setting and entry locks kept."""

        def held(locks: Locks[RnaPath]) -> Outcome[tuple[CategorySettings, CategorySettings]]:
            layers = tuple(layer for layer in members.unlocked(scene.view_layers) if layer.name in recipe.settings.layers and layer.name in current.settings.layers)
            return combined(
                lambda scene_pair, layer_pairs: (
                    CategorySettings(scene=scene_pair[0], layers={name: pair[0] for name, pair in layer_pairs}),
                    CategorySettings(scene=scene_pair[1], layers={**current.settings.layers, **{name: pair[1] for name, pair in layer_pairs}}),
                ),
                recipe.settings.scene.projected(scene, current.settings.scene, locks.of(SCENE_HOLDER)),
                accumulated(recipe.settings.layers[layer.name].projected(layer, current.settings.layers[layer.name], locks.of(layer.name)).map(lambda pair: (layer.name, pair)) for layer in layers),
            )

        return combined(
            lambda settings, locked: (
                EffectSetup(settings=settings[0], effects=recipe.effects),
                EffectSetup(settings=settings[1], effects=projected(current.effects, recipe.effects, locked=locked.whole(WHOLE), fields=locked.held)),
            ),
            SETTING_LOCKS.read(members.identity, scene).bind(held),
            ENTRY_LOCKS.read(members.identity, scene),
        )

    def applied(self, members: Members, scene: bpy.types.Scene, sparse: EffectSetup, /) -> Outcome[None]:
        """Writes sparse scene and view layer settings, absent fault for a layer the scene no longer holds, and sparse entries, locked entries and fields kept."""
        return paired(
            sparse.settings.scene.apply(scene).outcome.bind(
                lambda _: accumulated(layer_of(scene, name).bind(lambda layer: snapshot.apply(layer).outcome) for name, snapshot in sparse.settings.layers.items())
            ),
            ENTRY_LOCKS.read(members.identity, scene).bind(lambda locks: applied(self.effects, members.identity, scene, sparse.effects, locked=locks.whole(WHOLE), fields=locks.held)),
        ).map(lambda _: None)

    def rows(self, _members: Members, scope: "SetupScope[EffectSetup]", /) -> tuple[RowContent, ...]:
        """Draws setup presets as tiles above the member lists while a tile source is given."""
        return tuple(PresetGallery(listing=scope.listing, tile=partial(self.tiled, tile)) for tile in self.tile.to_list())

    def tiled(self, tile: Callable[[Identity, bpy.types.Scene, Key, tuple[Valued[Entry], ...]], Option[int]], identity: Identity, context: bpy.types.Context | None, setup: EffectSetup) -> Option[int]:
        """Returns the icon of the preview-enabled entries a setup projects over the context scene's entries, locks kept."""

        def shown_entries(scene: bpy.types.Scene, current: Mapping[Name, Valued[Entry]], locks: Locks[Key]) -> Option[int]:
            entries = tuple(held for held in projected(current, setup.effects, locked=locks.whole(WHOLE), fields=locks.held).values() if Enabled.PREVIEW in held.enables)
            return tile(identity, scene, f"{KEY}_{content_hash(EffectSetups, setup).hex()}", entries)

        return (
            option
            .of_optional(context)
            .bind(lambda held: rooted(bpy.types.Scene, held).to_option())
            .bind(lambda scene: paired(recorded(self.effects, identity, scene), ENTRY_LOCKS.read(identity, scene)).to_option().bind(lambda parts: shown_entries(scene, *parts)))
        )


class SetupScope[C: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True):
    """Setup recipes of a render set's capture over its unlocked member scenes."""

    members: Members
    capture: Capture[C]

    @property
    def listing(self) -> Listing[C]:
        """Setup preset actions with matches against the active scene."""
        return Listing(preset=self.capture.preset, current=self.current, matches=self.matched, applied=self.applied)

    def current(self, context: bpy.types.Context) -> Outcome[C]:
        """Captures active scene, substituting no source."""
        return rooted(bpy.types.Scene, context).bind(lambda scene: self.capture.captured(self.members, scene))

    def matched(self, context: bpy.types.Context, recipes: tuple[C, ...]) -> Outcome[tuple[bool, ...]]:
        """Answers per recipe whether projecting it leaves the active scene unchanged."""
        return rooted(bpy.types.Scene, context).bind(
            lambda scene: self.capture.captured(self.members, scene).bind(
                lambda held: accumulated(self.capture.projected(self.members, scene, recipe, held).map(lambda pair: pair[1] == held) for recipe in recipes)
            )
        )

    def applied(self, context: bpy.types.Context, recipe: C) -> Outcome[Answer]:
        """Applies recipe to each unlocked member scene it changes."""

        def planned(scene: bpy.types.Scene) -> Outcome[Option[tuple[bpy.types.Scene, C]]]:
            return self.capture.captured(self.members, scene).bind(
                lambda held: self.capture.projected(self.members, scene, recipe, held).map(lambda pair: Some((scene, pair[0])) if pair[1] != held else NOTHING)
            )

        def wrote(plans: tuple[Option[tuple[bpy.types.Scene, C]], ...]) -> Outcome[Answer]:
            changing = tuple(plan for held in plans for plan in held.to_list())
            match changing, plans:
                case (), ():
                    return Ok(Unchanged(reason="Every render set member is locked"))
                case (), _:
                    return Ok(Unchanged(reason="Unlocked render set members match setup"))
                case _:
                    return tallied(tuple(self.capture.applied(self.members, scene, sparse) for scene, sparse in changing))

        return self.members.member_scenes(context).bind(lambda scenes: accumulated(map(planned, self.members.unlocked(scenes)))).bind(wrote)


class RenderSet[C: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Render set stores, commands binding the set's members on call, menus, and section over the settings its categories sync and what its capture holds."""

    # --- [STATE]

    key: ClassVar[Key] = KEY
    record: ClassVar[TextRecord[Sets]] = TextRecord(key="render_set", form=Sets)
    scenes: ClassVar[Attachment[SceneMembership]] = Attachment(key="render_set", form=SceneMembership, owner=bpy.types.Scene)
    layers: ClassVar[Attachment[Membership]] = Attachment(key="render_set", form=Membership, owner=bpy.types.ViewLayer)
    capture: Capture[C]
    categories: tuple[Category, ...] = ()

    # --- [BINDING]

    def bound(self, identity: Identity) -> Outcome[Members]:
        """Resolves stores and each category's settings on its root."""
        selections = accumulated(
            accumulated(
                (parsed_path(setting) if isinstance(setting, str) else Ok(setting)).bind(lambda path: Descriptor.resolve(category.root, path, bpy.types.Property)) for setting in category.settings
            ).map(lambda found: (category, found))
            for category in self.categories
        )
        return combined(
            lambda sets, scenes, layers, resolved_selections: Members(
                identity=identity, sets=sets, scenes=scenes, layers=layers, categories=MappingProxyType(dict(resolved_selections)), recovery=Recovery.before_after(identity, "render_set_sync")
            ),
            self.record.attachment.bound(identity),
            self.scenes.bound(identity),
            self.layers.bound(identity),
            selections,
        )

    # --- [COMMANDS]

    @cached_property
    def commands(self) -> Mapping[Callable[[Members, Call[Empty]], Outcome[Answer]] | Callable[[Members, Call[Converting]], Outcome[Answer]], Operator[Empty] | Operator[Converting]]:
        """Set commands keyed by their step, each binding the set's members on call."""
        icons: tuple[tuple[Callable[[Members, Call[Empty]], Outcome[Answer]], rna_enums.IconItems], ...] = (
            (render_set_add, "ADD"),
            (render_set_adopt, "IMPORT"),
            (render_set_restore, "SCENE_DATA"),
            (render_set_unsync, "LOOP_BACK"),
            (render_set_remove, "REMOVE"),
        )

        def message(members: Members, context: bpy.types.Context, _properties: Converting) -> Outcome[tuple[str, ...]]:
            return members.members(context).map(lambda owners: (f"Converts {', '.join(owner.name for owner in owners)} to the form below",))

        converting = Operator.of(
            Converting, icon=Some("ARROW_LEFTRIGHT"), invoke=Some(Popup(partial(bpy.types.WindowManager.invoke_props_dialog))), draw=Some(partial(confirmed, self.bound, message, ("form",)))
        )
        locking = Operator.of(Empty, icon=Some("LOCKED"), invoke=Some(Suppressible[Empty](message=lambda _context, _record: Ok("Unlocking never-synced member copies every category from source"))))
        return MappingProxyType({
            **{step: Operator.of(Empty, icon=Some(icon))(BoundBody(self.bound, step)) for step, icon in icons},
            render_set_convert: converting(BoundBody(self.bound, render_set_convert)),
            render_set_lock: locking(BoundBody(self.bound, render_set_lock)),
        })

    @cached_property
    def syncs(self) -> tuple[Operator[Empty], ...]:
        """One sync command per category, keyed by its category and confirmed with its change counts."""

        def message(category: Category, members: Members, context: bpy.types.Context, _properties: Empty) -> Outcome[tuple[str, ...]]:
            return (
                MemberScope(members=members, owner_type=category.root, unlocked=True)
                .owners(context)
                .bind(lambda targets: transfers(members, category, context, targets))
                .map(
                    lambda rows: (
                        f"Writes {sum(map(len, (edit.after for _, _, edits in rows for edit in edits)))} {category.title} settings across {sum(bool(edits) for _, _, edits in rows)} render sets",
                    )
                )
            )

        return tuple(
            Operator.of(
                Empty,
                icon=Some("FILE_REFRESH"),
                named=Some(f"render_set_sync_{category.key}"),
                invoke=Some(Popup(partial(bpy.types.WindowManager.invoke_props_dialog))),
                draw=Some(partial(confirmed, self.bound, partial(message, category), ())),
            )(BoundBody(self.bound, partial(render_set_sync, category)))
            for category in self.categories
        )

    @property
    def listed(self) -> tuple[Operator[Empty] | Operator[Converting], ...]:
        """Commands in menu order."""
        commands = self.commands
        return (commands[render_set_add], commands[render_set_adopt], commands[render_set_restore], *self.syncs, commands[render_set_unsync], commands[render_set_convert])

    # --- [SECTIONS]

    def rows(self, members: Members) -> tuple[RowContent, ...]:
        """Capture rows, member lists, and one settings matrix per category with its setting locks."""
        scope = SetupScope(members=members, capture=self.capture)
        return (
            *self.capture.rows(members, scope),
            Property(target=Member(root=bpy.types.WindowManager, path=(members.sets.name, "across"))),
            ItemList[SceneMembership, bpy.types.Scene](
                key="render_set_scenes",
                collection=Member(root=bpy.types.BlendData, path=("scenes",)),
                active=Some(Member(root=bpy.types.Window, path=("scene",))),
                attachment=Some(self.scenes),
                where=Some(lambda context, _ui, item: members.form(context).bind(lambda form: members.copies(context).map(lambda scenes: item in scenes) if form is Form.COPIES else Ok(False))),
                side=tuple(OperatorButton(target=self.commands[step], keywords={"text": ""}) for step in (render_set_add, render_set_remove, render_set_lock)),
            ),
            ItemList[Membership, bpy.types.ViewLayer](
                key="render_set_layers",
                collection=Member(root=bpy.types.Scene, path=("view_layers",)),
                active=Some(Member(root=bpy.types.Window, path=("view_layer",))),
                attachment=Some(self.layers),
                cells=(Property(target=Member(root=bpy.types.ViewLayer, path=("use",)), keywords={"text": ""}),),
                where=Some(lambda context, _ui, _item: members.form(context).map(lambda form: form is Form.LAYERS)),
            ),
            *(
                Section(
                    key=category.key,
                    header=(Opens(target=PopupTarget(menu_key(category.preset), PopupKind.MENU), keywords={"text": ""}, icon=Some("PRESET")), OperatorButton(target=sync, keywords={"text": ""})),
                    rows=(
                        SettingsTable(
                            scope=MemberScope(members=members, owner_type=category.root, unlocked=False),
                            settings=tuple(descriptor.path for descriptor in members.categories[category]),
                            compound=((bpy.types.CurveMapping, lambda layout, owner, key: layout.template_curve_mapping(owner, key)),),
                            action=Some(lambda identity, setting: SETTING_LOCKS.drawn(setting.path, identity)),
                        ),
                    ),
                )
                for category, sync in zip(self.categories, self.syncs)
            ),
        )

    @property
    def section(self) -> Section:
        """Render set section: setup presets in its header, then rows over the members the drawing identity binds, the set registering what they read."""
        return Section(
            key=self.key,
            header=(Opens(target=PopupTarget(menu_key(self.capture.preset), PopupKind.MENU), keywords={"text": ""}, icon=Some("PRESET")),),
            rows=(Layout(builder=Some(lambda identity: self.controls[identity].map(lambda built: built[1])), prerequisites=(self,)),),
        )

    # --- [REGISTRATION]

    @cached_property
    def controls(self) -> Resource[Outcome[tuple[Members, tuple[RowContent, ...]]]]:
        """Holds the same bound controls during registration and drawing."""
        return Resource(made=lambda identity: nullcontext(self.bound(identity).map(lambda members: (members, self.rows(members)))), prerequisites=(self.record, self.scenes, self.layers))

    @property
    def prerequisites(self) -> tuple[Registrable, ...]:
        """Bound controls over the set, scene, and layer stores."""
        return (self.controls,)

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Outcome[Acquisitions]]:
        """Holds deferred edit transfer while registered, with the commands, the rows the section draws, and the preset menus over the extension's members."""
        with ExitStack() as stack:

            def acquired(members: Members, rows: tuple[RowContent, ...]) -> Acquisitions:
                deferred = stack.enter_context(identity.scheduler.deferred(partial(propagated, members)))

                def edited(scene: bpy.types.Scene, _updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
                    context = bpy.context

                    return rooted(bpy.types.WindowManager, context).map(
                        lambda manager: seq.iter(deferred)(
                            owner
                            for owner in ((scene, context.view_layer) if members.sets.struct(manager).across and scene == context.scene else ())
                            if owner is not None and any(isinstance(owner, category.root) for category in members.categories)
                        )
                    )

                listing = SetupScope(members=members, capture=self.capture).listing
                return (
                    OWNERSHIP,
                    SETTING_LOCKS.operator,
                    *self.commands.values(),
                    *self.syncs,
                    Layout(rows=rows),
                    PresetMenu(source=listing),
                    DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=partial(updated, (bpy.types.Scene,), edited)),
                    Menu(
                        key=self.key,
                        description="Create, sync, restore, and convert render sets",
                        body=Dropdown(
                            entries=(
                                *(OperatorButton(target=placed) for placed in self.listed),
                                Opens(target=PopupTarget(listing.key, PopupKind.MENU)),
                                *(Opens(target=PopupTarget(menu_key(category.preset), PopupKind.MENU)) for category in self.categories),
                            )
                        ),
                    ),
                    *(
                        PresetMenu(
                            source=Captured(
                                preset=category.preset,
                                scope=MemberScope(members=members, owner_type=category.root, unlocked=True),
                                selection=tuple(descriptor.path for descriptor in members.categories[category]),
                            )
                        )
                        for category in self.categories
                    ),
                )

            yield self.controls[identity].map(lambda built: acquired(*built))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LOCKS]


def locked_store[K](store: Stored[Locks[K]], *, scene: bpy.types.Scene) -> Outcome[Locks[K]]:
    """Reads a scene's locks from a store, none before the first lock."""
    return store.read(scene).map(lambda held: held.default_with(Locks[K]))


def held_owner(holder: object) -> Option[tuple[bpy.types.Scene, str]]:
    """Returns the scene of a drawn scene, view layer, or compositor entry with the holder's name, the empty name for the scene itself."""
    match holder:
        case bpy.types.Scene() as scene:
            return Some((scene, SCENE_HOLDER))
        case bpy.types.ViewLayer(id_data=bpy.types.Scene() as scene, name=name) | bpy.types.SceneCompositorEffect(id_data=bpy.types.Scene() as scene, name=name):
            return Some((scene, name))
        case _:
            return NOTHING


# --- [MEMBERS]


def shown(source: bpy.types.Scene, replaced: Iterable[bpy.types.Scene]) -> None:
    """Shows source in every window showing a replaced scene."""

    def switched(window: bpy.types.Window) -> None:
        window.scene = source

    held = frozenset(replaced)
    seq.iter(switched)(window for manager in bpy.data.window_managers for window in manager.windows if window.scene in held)


def removed(owner: bpy.types.Scene | tuple[bpy.types.Scene, bpy.types.ViewLayer]) -> Outcome[None]:
    """Removes a member scene, or a view layer from its scene."""
    match owner:
        case bpy.types.Scene() as scene:
            return catch(bpy.data.scenes.remove, exception=RuntimeError)(scene).map_error(partial(Fault.of, HostReason.REFUSED, scene))
        case (scene, layer):
            return catch(scene.view_layers.remove, exception=RuntimeError)(layer).map_error(partial(Fault.of, HostReason.REFUSED, layer))


def added(members: Members, source: bpy.types.Scene, name: str) -> Outcome[bpy.types.Scene]:
    """Copies source as retained member under name, the host suffixing a taken name."""
    return OWNERSHIP.made(members.identity, lambda: option.of_optional(source.copy()).to_result_with(partial(Fault.of, Reason.FAILED, f"{source!r}.copy")), of=Some(source)).bind(
        lambda scene: assigned(scene, {("name",): name}).map(lambda _: scene)
    )


def dropped(source: bpy.types.Scene, scenes: tuple[bpy.types.Scene, ...]) -> Outcome[Done]:
    """Shows source in place of copied members, then removes them, noting each removal."""
    shown(source, scenes)
    edits = tuple(removed(scene).map(lambda _: name) for scene in scenes for name in (scene.name,))
    return tallied(edits, tuple(("INFO", f"Removed {name}") for edit in edits for name in edit.to_option().to_list()))


# --- [SYNCHRONIZATION]


def transfers(
    members: Members, category: Category, context: bpy.types.Context, targets: tuple[Owner, ...]
) -> Outcome[tuple[tuple[Owner, Snapshot, tuple[Reparametrized[Value, RnaPath, RnaPath], ...]], ...]]:
    """Returns value edits per target from source category."""
    return members.captured(category, context).bind(
        lambda source: accumulated(Snapshot.capture(target, Some(members.categories[category])).map(lambda held: (target, held, transfer(held.tree, source.tree))) for target in targets)
    )


def written_transfers(members: Members, category: Category, context: bpy.types.Context, targets: tuple[Owner, ...]) -> Outcome[tuple[Applied, ...]]:
    """Applies source category, recording each target's pre-sync and synced values."""
    return members.captured(category, context).bind(
        lambda source: accumulated(members.recovery.recorded(target, ((target, source),), lambda ends: ends) for target in targets).map(lambda groups: tuple(chain.from_iterable(groups)))
    )


def propagated(members: Members, edited: Owner) -> Outcome[Option[str]]:
    """Copies category edits to other unlocked members in one undo step."""

    def wrote(others: tuple[Owner, ...]) -> Outcome[Option[str]]:
        return accumulated(
            Snapshot.capture(edited, Some(selected)).bind(lambda source: accumulated((applied_edit := source.apply(other)).outcome.map(lambda _: applied_edit) for other in others if other != edited))
            for category, selected in members.categories.items()
            if isinstance(edited, category.root)
        ).map(lambda outcomes: Some("Edit Across Render Sets") if any(applied_edit.written for group in outcomes for applied_edit in group) else NOTHING)

    return MemberScope(members=members, owner_type=bpy.types.Scene if isinstance(edited, bpy.types.Scene) else bpy.types.ViewLayer, unlocked=True).owners(bpy.context).bind(wrote)


# --- [STEPS]


def render_set_add(members: Members, call: Call[Empty]) -> Outcome[Answer]:
    """Copies the source scene as a new member."""
    return members.copies(call.context).bind(lambda scenes: added(members, scenes[0], f"{scenes[0].name} {len(scenes)}")).map(lambda scene: Done(notes=(("INFO", f"Added {scene.name}"),)))


def render_set_adopt(members: Members, call: Call[Empty]) -> Outcome[Answer]:
    """Adds unmarked scenes to the source render sets."""

    def joined_scenes(source: bpy.types.Scene) -> Outcome[Answer]:
        sources = frozenset(scene for _, mark in OWNERSHIP.held(members.identity) for scene in mark.of.to_list())
        unmarked = tuple(scene for scene in bpy.data.scenes if scene != source and scene not in sources and not scene.is_runtime_data and Mark.read(members.identity, scene).is_none())
        edits = tuple(OWNERSHIP.owned(members.identity, scene, of=Some(source)) for scene in unmarked)
        return tallied(edits, tuple(("INFO", f"Adopted {scene.name}") for edit in edits for scene in edit.to_option().to_list())) if edits else Ok(Unchanged(reason="No unmarked scene to adopt"))

    return members.source(call.context).bind(joined_scenes)


def render_set_restore(members: Members, call: Call[Empty]) -> Outcome[Answer]:
    """Removes copied members and shows the source scene."""

    def restored(scenes: tuple[bpy.types.Scene, ...]) -> Outcome[Answer]:
        source, *copies = scenes
        return dropped(source, tuple(copies)) if copies else Ok(Unchanged(reason=f"{source.name} holds no copied render set"))

    return members.copies(call.context).bind(restored)


def render_set_sync(category: Category, members: Members, call: Call[Empty]) -> Outcome[Answer]:
    """Copies the source settings of a category to unlocked render sets."""
    context, reason = call.context, f"Unlocked render sets match source {category.title} settings"

    def wrote(targets: tuple[Owner, ...]) -> Outcome[Answer]:
        return transfers(members, category, context, targets).bind(
            lambda rows: (
                written_transfers(members, category, context, targets)
                .map(Applied.join)
                .bind(lambda joined_applied: answered(joined_applied, reason, (("INFO", f"Synced {len(joined_applied.written)} {category.title} settings"),)))
                if any(edits for _, _, edits in rows)
                else Ok(Unchanged(reason=reason))
            )
        )

    return MemberScope(members=members, owner_type=category.root, unlocked=True).owners(context).bind(wrote)


def render_set_unsync(members: Members, call: Call[Empty]) -> Outcome[Answer]:
    """Restores the pre-sync settings of unlocked members, keeping records that fail to restore."""
    return (
        accumulated(
            MemberScope(members=members, owner_type=root, unlocked=True).owners(call.context).bind(lambda owners: accumulated(map(members.recovery.reverted, owners)))
            for root in dict.fromkeys(category.root for category in members.categories)
        )
        .map(lambda groups: sum(held for group in groups for held in group))
        .map(lambda count: Done(notes=(("INFO", f"Restored {count} render set members"),)) if count else Unchanged(reason="No render set holds synced settings"))
    )


def render_set_remove(members: Members, call: Call[Empty]) -> Outcome[Answer]:
    """Removes the active copied member."""

    def remove_active(source: bpy.types.Scene) -> Outcome[Answer]:
        match call.context.scene:
            case bpy.types.Scene() as scene if scene in OWNERSHIP.serving(members.identity, source):
                return dropped(source, (scene,))
            case _:
                return Error(Fault.of(Reason.ABSENT, call.context.scene, member=OWNERSHIP.key))

    return members.source(call.context).bind(remove_active)


def render_set_lock(members: Members, call: Call[Empty]) -> Outcome[Answer]:
    """Toggles the sync lock of the active member, first syncing every category into a never-synced member it unlocks."""
    context = call.context

    def configured(owner: Owner) -> Outcome[None]:
        def synced_first(held: Option[BeforeAfter]) -> Outcome[None]:
            return (
                accumulated(
                    written_transfers(members, category, context, targets)
                    for category in members.categories
                    for targets in (tuple(owner.view_layers) if isinstance(owner, bpy.types.Scene) and category.root is bpy.types.ViewLayer else (owner,) if isinstance(owner, category.root) else (),)
                    if targets
                ).map(lambda _: None)
                if held.is_none()
                else Ok(None)
            )

        return members.recovery.stored.read(owner).bind(synced_first)

    def changed(owner: Owner) -> Outcome[Answer]:
        record = members.membership(owner)
        unlocking = record.locked
        return (
            (configured(owner) if unlocking else Ok(None))
            .bind(lambda _: assigned(record, {("locked",): not unlocking}))
            .map(lambda _: Done(notes=(("INFO", f"{'Unlocked' if unlocking else 'Locked'} {owner.name}"),)))
        )

    def selected(form: Form) -> Outcome[Answer]:
        match form:
            case Form.COPIES:
                return rooted(bpy.types.Scene, context).bind(changed)
            case Form.LAYERS:
                return rooted(bpy.types.ViewLayer, context).bind(changed)

    return members.form(context).bind(selected)


def render_set_convert(members: Members, call: Call[Converting]) -> Outcome[Answer]:
    """Transfers render sets between copied scenes and view layers, removing created owners on failure and changing nothing under the current form."""
    form, context = Form[call.properties.form], call.context

    def switched(current: Sets, rollback: ExitStack) -> Outcome[Answer]:
        def committed(names: tuple[str, ...], old: tuple[bpy.types.Scene, ...] = ()) -> Outcome[tuple[str, ...]]:
            def replaced(scene: bpy.types.Scene) -> Outcome[tuple[str, ...]]:
                shown(scene, old)
                return accumulated(map(removed, old)).map(lambda _: names)

            return assigned(current, {("form",): form.name}).map(lambda _: rollback.pop_all()).bind(lambda _: members.source(context).bind(replaced) if old else Ok(names))

        def layered(scenes: tuple[bpy.types.Scene, ...]) -> Outcome[tuple[str, ...]]:
            source, *copies = scenes
            planned = tuple((scene, layer, scene.name if len(layers) == 1 else f"{scene.name} {layer.name}") for scene in copies for layers in (used(scene),) for layer in layers)

            def placed(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, name: str) -> Outcome[tuple[bpy.types.Scene, bpy.types.ViewLayer, bpy.types.ViewLayer]]:
                def created() -> tuple[bpy.types.Scene, bpy.types.ViewLayer, bpy.types.ViewLayer]:
                    target = source.view_layers.new(name)
                    rollback.callback(removed, (source, target))
                    return scene, layer, target

                return catch(created, exception=RuntimeError)().map_error(partial(Fault.of, HostReason.REFUSED, f"{source!r}.view_layers.new({name!r})"))

            def filled(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, target: bpy.types.ViewLayer) -> Outcome[str]:
                return (
                    Snapshot
                    .capture(layer)
                    .bind(lambda snapshot: snapshot.apply(target).outcome)
                    .bind(lambda _: samples(scene, layer).map(lambda count: written(target, ("samples",), count).map(lambda _: None)).default_value(Ok(None)))
                    .map(lambda _: target.name)
                )

            return accumulated(starmap(placed, planned)).bind(lambda targets: accumulated(starmap(filled, targets))).bind(lambda names: committed(names, tuple(copies)))

        def copied(source: bpy.types.Scene) -> Outcome[tuple[str, ...]]:
            def each(name: str) -> Outcome[str]:
                def retained_copy(scene: bpy.types.Scene) -> Outcome[str]:
                    rollback.callback(removed, scene)
                    return accumulated(removed((scene, layer)) for layer in tuple(scene.view_layers) if layer.name != name).map(lambda _: scene.name)

                return added(members, source, name).bind(retained_copy)

            return accumulated(each(layer.name) for layer in used(source)).bind(committed)

        match Form[current.form], form:
            case Form.COPIES, Form.LAYERS:
                converted = members.copies(context).bind(layered)
            case Form.LAYERS, Form.COPIES:
                converted = members.source(context).bind(copied)
            case _:
                return Ok(Unchanged(reason=f"Render sets use {call.properties.form.lower()}"))
        return converted.map(lambda names: Done(notes=tuple(("INFO", f"Created {name}") for name in names)))

    def held(manager: bpy.types.WindowManager) -> Outcome[Answer]:
        with ExitStack() as rollback:
            return switched(members.sets.struct(manager), rollback)

    return rooted(bpy.types.WindowManager, context).bind(held)


# --- [COMPOSITION] ----------------------------------------------------------------------

SETTING_LOCKS: Final = Locking[RnaPath](key="render_setup_locks", form=Locks[RnaPath], text=rna, parsed=parsed_path)
ENTRY_LOCKS: Final = Locking[Key](key="entry_locks", form=Locks[Key], text=str, parsed=Ok)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "ENTRY_LOCKS",
    "KEY",
    "OWNERSHIP",
    "SETTING_LOCKS",
    "WHOLE",
    "Capture",
    "Category",
    "CategorySettings",
    "Converting",
    "EffectSetup",
    "EffectSetups",
    "EntryLocks",
    "Form",
    "LockRequest",
    "MemberScope",
    "Members",
    "Membership",
    "Owner",
    "RenderSet",
    "SceneMembership",
    "Sets",
    "SetupScope",
    "Toggle",
    "added",
    "propagated",
    "removed",
    "render_set_add",
    "render_set_adopt",
    "render_set_convert",
    "render_set_lock",
    "render_set_remove",
    "render_set_restore",
    "render_set_sync",
    "render_set_unsync",
    "shown",
    "transfers",
]
