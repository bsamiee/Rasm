"""Effects that color each pixel by itself as one transform, and the commands that write LUT files."""

from collections.abc import Generator, Hashable, Iterable
from contextlib import contextmanager, ExitStack
from functools import cached_property, partial
from pathlib import Path
from tempfile import TemporaryDirectory
from types import MappingProxyType
from typing import Annotated, ClassVar, Final

import bpy
from expression import Error, NOTHING, Ok, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.files import SaveFile
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.addons.settings.definitions import PropertyCallbacks
from rasm.compositing.effects.catalog import EffectCatalog, SceneEffects
from rasm.compositing.effects.declaration import CompositorEffect
from rasm.compositing.effects.entries import PlacedEffect
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.ids.ownership import Ownership, OwnershipTag, Persistence
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.conditions import Condition, Count, JobRunning
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items, EnumItem
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.color import ConfigView, display_view, UserConfig, working_space
from rasm.rasters.color.lattices import Lattice, LATTICE_SIZES, Shaper
from rasm.rasters.color.processors import color_space, converted
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.rasters.files.luts import LutFormat, LutOutput
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.render.compositor_effects import Enabled
from rasm.render.execution.render import private
from rasm.render.formats import OutputFormat
from rasm.render.previews.fingerprints import content_fingerprint
from rasm.render.previews.scene import PreviewScene

# --- [VALUES] ---------------------------------------------------------------------------

FORMATS: Final = MappingProxyType({row.name: row for row in (*LutFormat.writable(), *LutFormat.bakeable())})

# --- [TYPES] ----------------------------------------------------------------------------

# --- [EFFECTS]


class ColorState(msgspec.Struct, frozen=True, kw_only=True):
    """What the colors of a scene's effects depend on, equal for as long as they stay the same."""

    scene: IdReference[bpy.types.Scene]
    content: tuple[Hashable, ...]


class ColorSteps(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Effects of a scene that color each pixel by itself, in stack order, and the view that shows their result.

    `view` is `None` once an effect formed the picture for a display. `left` says why each other effect is not among them.
    """

    preview: PreviewScene
    scene: bpy.types.Scene
    entries: tuple[bpy.types.SceneCompositorEffect, ...]
    view: DisplayView | None = None
    left: tuple[Fault, ...] = ()

    def state(self) -> Outcome[ColorState]:
        """Reads what the colors depend on. An effect whose content no hash covers makes each state its own."""
        render, config = self.scene.render, PyOpenColorIO.GetCurrentConfig()
        timing = SceneFrame.of(self.scene), render.fps, render.fps_base, render.frame_map_old, render.frame_map_new
        color = config.getCacheID(config.getCurrentContext()), bpy.data.colorspace.working_space, self.view
        contents = content_fingerprint(self.entries).map(lambda keys: tuple(key.to_optional() or object() for key in keys))
        return contents.map(lambda keys: ColorState(scene=IdReference.of(self.scene), content=(*timing, *color, *keys)))

    def sampled(self, addon: Addon, pixels: NDArray[numpy.float32], /) -> Outcome[NDArray[numpy.float32]]:
        """Renders working-space pixels through the effects and the view."""
        view = self.view
        rendered = self.preview.sampled(addon, self.scene, self.entries, pixels)
        return rendered if view is None else rendered.bind(lambda values: view.form(PyOpenColorIO.GetCurrentConfig(), values, working_space()))

    def transform(self, addon: Addon, lattice: Lattice, /) -> Outcome[PyOpenColorIO.GroupTransform]:
        """Samples the colors at the nodes of a lattice into a table."""
        return lattice.samples().bind(partial(self.sampled, addon)).map(lattice.transform)


class ColorChain(msgspec.Struct, frozen=True, kw_only=True):
    """Finds the effects of a scene that one LUT can hold: those that color each pixel by itself, under no mask.

    `enabled` takes the effects that run in renders or those that run in previews, and `kinds` narrows them. `forming` is the effect that forms the picture for a display in place of the scene's view.
    """

    catalog: EffectCatalog
    kinds: frozenset[Identifier] | None = None
    enabled: Enabled = Enabled.RENDER
    forming: CompositorEffect | None = None
    preview: PreviewScene = PreviewScene()

    def steps(self, addon: Addon, scene: bpy.types.Scene, /) -> ColorSteps:
        """Reads the effects a scene runs now."""
        namespace, forming = addon.manifest.id, self.forming
        placed = {held.owner: held for held in SceneEffects(scene, self.catalog, namespace).entries()}
        running = (entry for entry in scene.compositor_effects if self.enabled in Enabled.read(entry) and self._wanted(namespace, entry))
        checked = tuple((entry, self.check(entry, placed.get(entry))) for entry in running)
        entries = tuple(entry for entry, found in checked if found.is_ok())
        formed = forming is not None and any(placed[entry].effect.kind == forming.kind for entry in entries)
        left = tuple(fault for _, found in checked for fault in found.swap().default_value(()))
        return ColorSteps(preview=self.preview, scene=scene, entries=entries, view=None if formed else display_view(scene), left=left)

    @staticmethod
    def check(entry: bpy.types.SceneCompositorEffect, placed: PlacedEffect | None, /) -> Outcome[bpy.types.SceneCompositorEffect]:
        """Refuses an effect a LUT cannot hold."""
        if placed is None:
            return Error(Fault.of(Reason.ABSENT, entry.name, member="offered effect"))
        if not placed.effect.pointwise:
            return Error(Fault.of(Reason.OUTSIDE, "A LUT", entry.name, member="effects that color each pixel by itself"))
        return (
            placed
            .structure()
            .filter_with(lambda held: held.blend is None or not held.blend.masks, lambda _: Fault.of(Reason.OUTSIDE, "A LUT", f"the masks of {entry.name}", member="unmasked effects"))
            .map(lambda _: entry)
        )

    def _wanted(self, namespace: str, entry: bpy.types.SceneCompositorEffect, /) -> bool:
        if self.kinds is not None:
            running = self.catalog.running(entry, namespace)
            return running is not None and running.kind in self.kinds
        pinned = frozenset(held.ownership.key for held in self.catalog.pinned)
        return option.of_optional(entry.node_group).bind(partial(OwnershipTag.read, namespace)).filter(lambda mark: mark.key in pinned).is_none()


# --- [FORMS]


def _formats(rows: Iterable[LutFormat], /) -> tuple[EnumItem, ...]:
    return enum_items((row.name, f"{row.name} (.{row.extension})", "") for row in rows)


class LatticeFields(bpy.types.PropertyGroup):
    """Size and spacing of the colors a table is sampled at.

    Blender gives an operator its settings without the methods of their form, so what a form works out is a function of the settings.
    """

    size: Annotated[int, bpy.props.IntProperty(name="Size", description="Colors sampled along each axis", min=LATTICE_SIZES.start, max=LATTICE_SIZES[-1], default=Lattice().size)]
    spacing: Annotated[str, bpy.props.EnumProperty(name="Shaper", description="Encoding ahead of the table", items=enum_items(Shaper), default=type(Lattice().shaper).__name__)]

    @staticmethod
    def lattice(settings: "LatticeFields", /) -> Lattice:
        """Returns the lattice of the settings."""
        return Lattice(size=settings.size, shaper=msgspec.convert({"kind": settings.spacing}, Shaper.__value__))


class LutFile(LatticeFields):
    """LUT file to write, in a format that holds a table. A format that holds the operations themselves keeps them exact."""

    format: Annotated[str, bpy.props.EnumProperty(name="Format", items=_formats(LutFormat.bakeable()))]

    @staticmethod
    def extensions(settings: "LutFile", /) -> tuple[str]:
        """Returns the suffix of the chosen format."""
        return (f".{FORMATS[settings.format].extension}",)

    @staticmethod
    def output(settings: "LutFile", /) -> LutOutput:
        """Returns the writer of the chosen format, sampling at the lattice where the format cannot hold the operations."""
        form = FORMATS[settings.format]
        return LutOutput(format=form, lattice=NOTHING if form in LutFormat.writable() else Some(LatticeFields.lattice(settings)))


class CorrectionFile(LutFile):
    """File of one ASC color correction, which its own formats hold as well."""

    format: Annotated[str, bpy.props.EnumProperty(name="Format", items=_formats(FORMATS.values()))]


class EffectView(LatticeFields):
    """Effect to install as a view of Blender's own."""

    entry: Annotated[str, bpy.props.EnumProperty(name="Effect", description="Effect to sample, the first in stack order by default", items=())]
    view: Annotated[str, bpy.props.StringProperty(name="View", description="Name of the installed view, the effect's own when empty")]
    description: Annotated[str, bpy.props.StringProperty(name="Description", description="Description of the installed view")]


# --- [COMMANDS]


class LutExport(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Writes the colors of a scene's effects or of the active strip's modifiers to LUT files, and installs an effect as a view.

    `viewed` are the kinds of effects offered as a view.
    """

    chain: ColorChain
    viewed: frozenset[Identifier] = frozenset()
    lattices: ClassVar[Ownership[bpy.types.Scene]] = Ownership(kind=bpy.types.Scene, key="lattice", persistence=Persistence.RUNTIME, single=False)
    modifiers: ClassVar[Descriptor] = Descriptor(root=bpy.types.WorkSpace, owner="sequencer_scene.sequence_editor.active_strip", prop=bpy.types.Strip.bl_rna.properties["modifiers"])
    idle: ClassVar[Condition] = ~JobRunning(kind="RENDER")

    @cached_property
    def baking(self) -> Operator[LutFile]:
        """Command writing the color effects of the scene."""
        return Operator(form=LutFile, run=self.bake_effects, label="Color LUT", condition=self.idle, invoke=SaveFile[LutFile](extensions=LutFile.extensions), options=frozenset())

    @cached_property
    def strip_baking(self) -> Operator[LutFile]:
        """Command writing the active strip's modifiers."""
        return Operator(form=LutFile, run=self.bake_strip, condition=Count(collection=self.modifiers) & self.idle, invoke=SaveFile[LutFile](extensions=LutFile.extensions), options=frozenset())

    @cached_property
    def installing(self) -> Operator[EffectView]:
        """Command adding an effect to Blender's own views."""
        return Operator(
            form=EffectView,
            run=self.install_view,
            label="Install Effect as View",
            condition=self.idle,
            callbacks=lambda addon: {"entry": PropertyCallbacks[EffectView](items=partial(self._viewable, addon))},
            invoke=Popup.dialog(),
            options=frozenset(),
        )

    # --- [EFFECTS]

    def bake_effects(self, call: Call[LutFile]) -> Outcome[OperatorResult]:
        """Bake the color effects of this scene and its view into a LUT file."""

        def baked(steps: ColorSteps) -> Outcome[OperatorResult]:
            written = steps.transform(call.addon, LatticeFields.lattice(call.properties)).bind(partial(_written, call))
            return written.map(lambda finished: msgspec.structs.replace(finished, skipped=steps.left))

        return context_member(call.context, bpy.types.Scene).map(partial(self.chain.steps, call.addon)).bind(baked)

    def install_view(self, call: Call[EffectView]) -> Outcome[OperatorResult]:
        """Add an effect of this scene to Blender's own views, which the viewport and image editors offer after a restart."""
        addon, settings, chain = call.addon, call.properties, self.chain

        def configured(scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect) -> Outcome[OperatorResult]:
            name = settings.view or entry.name
            steps = ColorSteps(preview=chain.preview, scene=scene, entries=(entry,))
            return (
                steps
                .transform(addon, LatticeFields.lattice(settings))
                .bind(
                    lambda transform: UserConfig(views=(ConfigView(name=name, description=settings.description, transform=partial(Ok, transform), space=working_space()),)).install(addon.manifest.id)
                )
                .map(lambda path: Finished(reports=(("INFO", f"Added the view {name} to {path}"),)))
            )

        def found(scene: bpy.types.Scene) -> Outcome[OperatorResult]:
            entry = option.of_optional(scene.compositor_effects.get(settings.entry)).to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=settings.entry))
            placed = SceneEffects(scene, chain.catalog, addon.manifest.id).find(settings.entry)
            return combined(entry, placed).bind(chain.check).bind(partial(configured, scene))

        return context_member(call.context, bpy.types.Scene).bind(found)

    def _viewable(self, addon: Addon, _owner: BpyStruct, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
        scenes = option.of_optional(context).bind(lambda held: context_member(held, bpy.types.Scene).to_option()).to_list()
        placed = (held for scene in scenes for held in SceneEffects(scene, self.chain.catalog, addon.manifest.id).entries())
        return enum_items((held.owner.name, held.owner.name, held.effect.title) for held in placed if held.effect.kind in self.viewed)

    # --- [STRIPS]

    @contextmanager
    def staged(self, addon: Addon) -> Generator[Outcome[bpy.types.Scene]]:
        """Owns a marked runtime scene, removed on exit on every path."""
        built = self.lattices.acquire(addon.manifest.id, lambda: bpy_call("LUT Lattice", bpy.data.scenes.new, "LUT Lattice"))
        with ExitStack() as scope:
            match built:
                case Ok(scene):
                    scope.callback(bpy.data.scenes.remove, scene)
                    scope.enter_context(private(scene))
                case Error():
                    pass
            yield built

    def sequenced(self, call: Call[LutFile], active: bpy.types.Strip, space: str) -> Outcome[OperatorResult]:
        """Samples strip modifiers in one sequencer render over their native space."""
        config = PyOpenColorIO.GetCurrentConfig()

        def arranged(scene: bpy.types.Scene, look: Path, size: tuple[int, int], nodes: Path) -> Outcome[None]:
            frame = scene.frame_start
            match scene.sequence_editor_create().strips.new_image(name=nodes.stem, filepath=str(nodes), channel=1, frame_start=frame), scene.sequencer_colorspace_settings:
                case bpy.types.ImageStrip(
                    colorspace_settings=bpy.types.ColorManagedInputColorspaceSettings() as strip_space
                ) as strip, bpy.types.ColorManagedSequencerColorspaceSettings() as sequencer:
                    settings: dict[str, Value] = {
                        "render.resolution_x": size[0],
                        "render.resolution_y": size[1],
                        "render.resolution_percentage": 100,
                        "render.use_sequencer": True,
                        "render.use_compositing": False,
                        "render.filepath": str(look),
                        "frame_end": frame,
                    }
                    written = color_space(config, PyOpenColorIO.ROLE_SCENE_LINEAR).bind(
                        lambda linear: write(scene, {**settings, **OutputFormat.lossless(linear.getName()).members("render.image_settings")})
                    )
                    return combined(written, write(sequencer, {"name": space}), write(strip_space, {"name": space})).bind(
                        lambda *_: accumulated(
                            Snapshot.capture(modifier).bind(lambda snapshot: snapshot.apply(strip.modifiers.new(name=modifier.name, type=modifier.type)).outcome) for modifier in active.modifiers
                        ).map(lambda _: None)
                    )
                case strip, _:
                    return Error(Fault.of(Reason.ABSENT, strip, member="colorspace_settings"))

        def rendered(folder: Path, scene: bpy.types.Scene, plane: NDArray[numpy.float32]) -> Outcome[NDArray[numpy.float32]]:
            height, width = plane.shape[:2]
            return (
                ImageFile(pixels=plane, colorspace=space)
                .written(folder / "nodes.exr", Storage(), {}, config)
                .bind(partial(arranged, scene, folder / "look", (width, height)))
                .bind(lambda _: call_operator(bpy.ops.render.render, {"scene": scene.name, "animation": True}))
                .bind(lambda _: read_file(Path(scene.render.frame_path(frame=scene.frame_start)), config, channels=Some((0, 1, 2))))
                .bind(lambda look: converted(config, PyOpenColorIO.ColorSpaceTransform(src=look.colorspace, dst=space), look.pixels))
            )

        lattice = LatticeFields.lattice(call.properties)
        with self.staged(call.addon) as built, TemporaryDirectory(dir=bpy.app.tempdir or None) as folder:
            return built.bind(lambda scene: lattice.samples().bind(partial(rendered, Path(folder), scene))).map(lattice.transform).bind(partial(_written, call))

    def bake_strip(self, call: Call[LutFile]) -> Outcome[OperatorResult]:
        """Bake active strip modifiers in sequencer space."""
        match self.modifiers.owner_of(call.context).to_optional():
            case bpy.types.Strip(id_data=bpy.types.Scene(sequencer_colorspace_settings=bpy.types.ColorManagedSequencerColorspaceSettings(name=space))) as active:
                return self.sequenced(call, active, space)
            case _:
                return Error(Fault.of(Reason.ABSENT, self.modifiers.root, member=self.modifiers.owner))

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> Declarations:
        """The preview that samples the effects, and what a strip is sampled in."""
        return self.chain.preview, self.lattices

    def declarations(self, _addon: Addon) -> Declarations:
        """Returns the commands."""
        return self.baking, self.strip_baking, self.installing


# --- [OPERATIONS] -----------------------------------------------------------------------


def _written(call: Call[LutFile], transform: PyOpenColorIO.GroupTransform, /) -> Outcome[Finished]:
    return LutFile.output(call.properties).written({call.paths[0]: transform}).map(Finished.wrote)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ColorChain", "ColorState", "ColorSteps", "CorrectionFile", "LutExport", "LutFile"]
