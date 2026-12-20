"""Scene and view-layer membership, category transfer, and render set selection."""

from collections.abc import Iterable, Mapping
from enum import auto, Enum
from itertools import chain
from typing import Annotated, Final

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.settings.attachments import Attached
from rasm.addons.settings.presets import Preset
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.ids.ownership import Ownership, Saved
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_choices
from rasm.datablocks.rna.paths import RnaPath, rooted
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.assignments import Applied
from rasm.datablocks.snapshots.records import Snapshot, SNAPSHOT_DECODER
from rasm.datablocks.snapshots.recovery import Recovery
from rasm.datablocks.snapshots.restoration import BeforeAfter
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import label
from rasm.records.trees import Reparametrized, transfer
from rasm.render_outputs.view_layers.selection import layer_of

# --- [TYPES] ----------------------------------------------------------------------------

type Owner = bpy.types.Scene | bpy.types.ViewLayer


class Form(Enum):
    """Render set form."""

    LAYERS = auto()
    COPIES = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

KEY: Final[Key] = "render_sets"
OWNERSHIP: Final = Ownership(kind=bpy.types.Scene, key="render_set", saved=Saved.ALWAYS, single=False)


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
            match OWNERSHIP.marked(self.identity.manifest.id, scene).bind(lambda mark: mark.of).to_optional():
                case bpy.types.Scene() as source:
                    return source
                case _:
                    return scene

        return rooted(bpy.types.Scene, context).map(sourced)

    def copies(self, context: bpy.types.Context) -> Outcome[tuple[bpy.types.Scene, ...]]:
        """Returns source, then its member scenes in data order."""
        return self.source(context).map(lambda source: (source, *OWNERSHIP.serving(self.identity.manifest.id, source)))

    def member_scenes(self, context: bpy.types.Context, *, form: Form | None = None) -> Outcome[tuple[bpy.types.Scene, ...]]:
        """Returns member scenes under copy form, else source scene."""
        return (self.form(context) if form is None else Ok(form)).bind(lambda selected: self.copies(context) if selected is Form.COPIES else self.source(context).map(lambda scene: (scene,)))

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

        def included(owner: Owner) -> tuple[tuple[bpy.types.Scene, Option[bpy.types.ViewLayer]], ...]:
            match owner:
                case bpy.types.Scene() as scene if self.scenes.struct(scene).rendered:
                    return ((scene, NOTHING),)
                case bpy.types.ViewLayer(use=True, id_data=bpy.types.Scene() as scene) as layer:
                    return ((scene, Some(layer)),)
                case _:
                    return ()

        return self.members(context).map(lambda owners: tuple(chain.from_iterable(map(included, owners))))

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

    def transfers(self, category: Category, source: Snapshot, targets: tuple[Owner, ...]) -> Outcome[tuple[tuple[Reparametrized[Value, RnaPath, RnaPath], ...], ...]]:
        """Computes the source edits needed by each target in input order."""
        selection = Some(self.categories[category])
        return accumulated(Snapshot.capture(target, selection).map(lambda held: transfer(held.tree, source.tree)) for target in targets)

    def applied(self, source: Snapshot, targets: tuple[Owner, ...]) -> Outcome[Applied]:
        """Writes source settings to each target and retains prior values for restoration."""
        return accumulated(self.recovery.recorded(target, ((target, source),), lambda ends: ends) for target in targets).map(lambda groups: Applied.join(tuple(chain.from_iterable(groups))))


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
                lambda form: self.members.member_scenes(context, form=form).map(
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["KEY", "OWNERSHIP", "Category", "Form", "MemberScope", "Members", "Membership", "Owner", "SceneMembership", "Sets"]
