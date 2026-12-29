"""Members of a render set, and the render settings they share by the job those do."""

from collections.abc import Iterable, Mapping
from enum import Enum
from typing import Annotated, Final

import bpy
from cycles.presets import AddPresetIntegrator, AddPresetPerformance, AddPresetSampling, AddPresetViewportSampling
from expression import Ok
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
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import Identifier
from rasm.records.names import label
from rasm.render.resolution.framing import Framing
from rasm.render.view_layers.selection import layer_of, rendered_layers

# --- [VALUES] ---------------------------------------------------------------------------

KEY: Final[Identifier] = "render_sets"
OWNERSHIP: Final = Ownership(kind=bpy.types.Scene, key="render_set", persistence=Persistence.FAKE_USER, single=False)

# --- [TYPES] ----------------------------------------------------------------------------

type Owner = bpy.types.Scene | bpy.types.ViewLayer


class Form(Enum):
    """Render set form."""

    LAYERS = bpy.types.ViewLayer
    COPIES = bpy.types.Scene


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
            mark = OWNERSHIP.tag(self.addon.manifest.id, scene).to_optional()
            return mark.source if mark is not None and isinstance(mark.source, bpy.types.Scene) else scene

        return context_member(context, bpy.types.Scene).map(sourced)

    def copies(self, context: bpy.types.Context) -> Outcome[tuple[bpy.types.Scene, ...]]:
        """Returns source, then its member scenes in data order."""
        return self.source(context).map(lambda source: (source, *(copy for copy, _ in OWNERSHIP.blocks(self.addon.manifest.id, source=source))))

    def scenes_for(self, context: bpy.types.Context, /) -> Outcome[tuple[Form, tuple[bpy.types.Scene, ...]]]:
        """Reads the form once, with the source and any copies it includes."""
        return self.form(context).bind(lambda form: (self.copies(context) if form is Form.COPIES else self.source(context).map(lambda scene: (scene,))).map(lambda scenes: (form, scenes)))

    def members(self, context: bpy.types.Context) -> Outcome[tuple[Owner, ...]]:
        """Returns members in file order."""
        return self.scenes_for(context).map(lambda held: held[1] if held[0] is Form.COPIES else tuple(held[1][0].view_layers))

    def rendered(self, context: bpy.types.Context, /, *, split_layers: bool = False) -> Outcome[tuple[tuple[bpy.types.Scene, bpy.types.ViewLayer | None], ...]]:
        """Returns included scenes and their used layers, keeping copies whole unless layers are requested."""

        def selected(form: Form, scenes: tuple[bpy.types.Scene, ...]) -> tuple[tuple[bpy.types.Scene, bpy.types.ViewLayer | None], ...]:
            return tuple(
                (scene, layer)
                for scene in scenes
                if form is Form.LAYERS or self.scenes.struct(scene).rendered
                for layer in (rendered_layers(scene) if split_layers or form is Form.LAYERS else (None,))
            )

        return self.scenes_for(context).map(lambda held: selected(*held))

    def membership(self, owner: Owner) -> Membership:
        """Returns the membership group of a member scene or view layer."""
        return self.scenes.struct(owner) if isinstance(owner, bpy.types.Scene) else self.layers.struct(owner)

    def unlocked[O: Owner](self, owners: Iterable[O]) -> tuple[O, ...]:
        """Returns unlocked owners in given order."""
        return tuple(owner for owner in owners if not self.membership(owner).locked)

    # --- [SETTINGS]

    def selected(self, root: type[bpy.types.Scene] | type[bpy.types.ViewLayer]) -> tuple[Descriptor, ...]:
        """Resolved settings of every category on root."""
        return tuple(descriptor for category, descriptors in self.categories.items() if category.root is root for descriptor in descriptors)

    def captured(self, category: Category, context: bpy.types.Context) -> Outcome[Snapshot]:
        """Captures category from source scene or its layer named like active one."""

        def origin(scene: bpy.types.Scene) -> Outcome[Owner]:
            return Ok(scene) if category.root is bpy.types.Scene else context_member(context, bpy.types.ViewLayer).bind(lambda layer: layer_of(scene, layer.name))

        return self.source(context).bind(origin).bind(lambda source: Snapshot.capture(source, self.categories[category]))

    def transfers(self, category: Category, source: Snapshot, targets: tuple[Owner, ...]) -> Outcome[tuple[Mapping[str, Value], ...]]:
        """Returns the source values each target holds otherwise, by data path in input order."""
        return accumulated(
            Snapshot.capture(target, self.categories[category]).map(lambda held: {path: value for path, value in source.values.items() if held.values.get(path, value) != value}) for target in targets
        )

    def changes(self, category: Category, context: bpy.types.Context, /) -> Outcome[tuple[Snapshot, tuple[Owner, ...], int]]:
        """Returns the source, unlocked targets that differ from it, and the total number of settings to copy."""
        return combined(self.captured(category, context), MemberScope(self, category.root).owners(context)).bind(
            lambda source, targets: self.transfers(category, source, targets).map(lambda rows: (source, tuple(target for target, row in zip(targets, rows, strict=True) if row), sum(map(len, rows))))
        )

    def applied(self, source: Snapshot, targets: tuple[Owner, ...]) -> Outcome[WriteReport]:
        """Writes source settings to each target and retains prior values for restoration."""
        return accumulated(self.recovery.apply(target, ((target, source),)) for target in targets).map(WriteReport.join)


class MemberScope(msgspec.Struct, frozen=True):
    """Owners selected by set form and sync locks."""

    members: Members
    owner_type: type[bpy.types.Scene] | type[bpy.types.ViewLayer]
    unlocked: bool = True

    def owners(self, context: bpy.types.Context) -> Outcome[tuple[Owner, ...]]:
        """Returns owners of the member scenes, unlocked ones alone when `unlocked` is set."""

        def reached(form: Form, scenes: tuple[bpy.types.Scene, ...]) -> tuple[Owner, ...]:
            layered = self.owner_type is bpy.types.ViewLayer
            held = self.members.unlocked(scenes) if self.unlocked and (form is Form.COPIES or not layered) else scenes
            if not layered:
                return held
            layers = tuple(layer for scene in held for layer in scene.view_layers)
            return self.members.unlocked(layers) if self.unlocked else layers

        return self.members.scenes_for(context).map(lambda held: reached(*held))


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
