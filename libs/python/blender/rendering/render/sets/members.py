"""Members of a render set, and the render settings they share by the job those do."""

from collections.abc import Iterable, Mapping
from enum import auto, Enum
from itertools import chain
from typing import Annotated, Final

import bpy
from cycles.presets import AddPresetIntegrator, AddPresetPerformance, AddPresetSampling, AddPresetViewportSampling
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.settings.attachments import Attached
from rasm.addons.settings.presets import Preset
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import WriteReport
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.recovery import RevertibleEdit
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import label
from rasm.render.resolution.framing import Framing
from rasm.render.view_layers.selection import layer_of

# --- [VALUES] ---------------------------------------------------------------------------

KEY: Final[Identifier] = "render_sets"
OWNERSHIP: Final = Ownership(kind=bpy.types.Scene, key="render_set", persistence=Persistence.FAKE_USER, single=False)

# --- [TYPES] ----------------------------------------------------------------------------

type Owner = bpy.types.Scene | bpy.types.ViewLayer


class Form(Enum):
    """Render set form."""

    LAYERS = auto()
    COPIES = auto()


class Sets(bpy.types.PropertyGroup):
    """File render set settings."""

    form: Annotated[str, bpy.props.EnumProperty(name="Render Sets", description="Copied scenes or view layers of one scene", items=enum_items(Form), default=Form.LAYERS.name)]
    across: Annotated[bool, bpy.props.BoolProperty(name="Edit Across", description="Copy category edits to unlocked members")]


class Membership(bpy.types.PropertyGroup):
    """Sync lock of a member view layer, the host's `use` its render inclusion."""

    locked: Annotated[bool, bpy.props.BoolProperty(name="Locked")]


class SceneMembership(Membership):
    """Sync lock and render inclusion of a member scene."""

    rendered: Annotated[bool, bpy.props.BoolProperty(name="Render", default=True)]


class Category(msgspec.Struct, frozen=True, kw_only=True):
    """Settings of one category on a scene or its view layers, by data path."""

    key: Identifier
    settings: tuple[str, ...]
    root: type[bpy.types.Scene] | type[bpy.types.ViewLayer] = bpy.types.Scene

    @property
    def title(self) -> str:
        """Display name of category key."""
        return label(self.key)

    @property
    def preset(self) -> Preset[Snapshot]:
        """Preset of the category's settings."""
        return Preset(key=self.key, decoder=msgspec.json.Decoder(Snapshot))


class Members(msgspec.Struct, frozen=True, kw_only=True):
    """Stores and resolved descriptors every set operation reads."""

    addon: Addon
    sets: Attached[Sets]
    scenes: Attached[SceneMembership]
    layers: Attached[Membership]
    categories: Mapping[Category, tuple[Descriptor, ...]]
    recovery: RevertibleEdit

    # --- [MEMBERSHIP]

    def form(self, context: bpy.types.Context) -> Outcome[Form]:
        """Reads file render set form from window manager."""
        return context_member(context, bpy.types.WindowManager).map(lambda manager: Form[self.sets.struct(manager).form])

    def source(self, context: bpy.types.Context) -> Outcome[bpy.types.Scene]:
        """Returns marked source of active scene, else active scene."""

        def sourced(scene: bpy.types.Scene) -> bpy.types.Scene:
            match OWNERSHIP.tag(self.addon.manifest.id, scene).bind(lambda mark: option.of_optional(mark.source)).to_optional():
                case bpy.types.Scene() as source:
                    return source
                case _:
                    return scene

        return context_member(context, bpy.types.Scene).map(sourced)

    def copies(self, context: bpy.types.Context) -> Outcome[tuple[bpy.types.Scene, ...]]:
        """Returns source, then its member scenes in data order."""
        return self.source(context).map(lambda source: (source, *(copy for copy, _ in OWNERSHIP.blocks(self.addon.manifest.id, source=source))))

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

        return self.source(context).bind(origin).bind(lambda source: Snapshot.capture(source, self.categories[category]))

    def transfers(self, category: Category, source: Snapshot, targets: tuple[Owner, ...]) -> Outcome[tuple[Mapping[str, Value], ...]]:
        """Returns the source values each target holds otherwise, by data path in input order."""
        return accumulated(
            Snapshot.capture(target, self.categories[category]).map(lambda held: {path: value for path, value in source.values.items() if held.values.get(path, value) != value}) for target in targets
        )

    def applied(self, source: Snapshot, targets: tuple[Owner, ...]) -> Outcome[WriteReport]:
        """Writes source settings to each target and retains prior values for restoration."""
        return accumulated(self.recovery.apply(target, ((target, source),)) for target in targets).map(WriteReport.join)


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


# --- [COMPOSITION] ----------------------------------------------------------------------

_MEMBERS: Final = tuple(prop.identifier for prop in bpy.types.RenderSettings.bl_rna.properties)
CATEGORIES: Final[tuple[Category, ...]] = tuple(
    Category(key=key, settings=settings)
    for key, settings in {
        "sampling": (
            "render.engine",
            "cycles.device",
            *AddPresetSampling.preset_values,
            *AddPresetViewportSampling.preset_values,
            "cycles.denoising_use_gpu",
            "cycles.preview_denoising_use_gpu",
            "eevee",
        ),
        "light_paths": (*AddPresetIntegrator.preset_values, "cycles.sample_clamp_direct", "cycles.sample_clamp_indirect"),
        "simplify": (
            "render.use_simplify",
            "render.simplify_subdivision_render",
            "render.simplify_child_particles_render",
            "render.simplify_volumes",
            "cycles.dicing_rate",
            "cycles.preview_dicing_rate",
            "cycles.offscreen_dicing_scale",
            "cycles.max_subdivisions",
        ),
        "motion_blur": tuple(f"render.{name}" for name in _MEMBERS if "motion_blur" in name),
        "film": (
            "render.film_transparent",
            "render.filter_size",
            "cycles.film_exposure",
            "cycles.film_transparent_glass",
            "cycles.film_transparent_roughness",
            "cycles.pixel_filter_type",
            "cycles.filter_width",
        ),
        "performance": (
            *AddPresetPerformance.preset_values,
            "cycles.use_auto_tile",
            *(f"render.{name}" for name in _MEMBERS if name.startswith("compositor_") and not name.startswith("compositor_proxy_")),
        ),
        "color_management": ("display_settings", "view_settings", "sequencer_colorspace_settings"),
        "resolution": tuple(f"render.{name}" for name in Framing.native),
        "output_format": ("render.image_settings",),
    }.items()
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Category", "Members"]
