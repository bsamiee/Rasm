"""Bakes native strip modifiers and compositor effects into LUT files."""

from collections.abc import Callable, Generator, Iterable
from contextlib import contextmanager, ExitStack
from functools import cached_property, partial
from pathlib import Path
from tempfile import TemporaryDirectory
from types import MappingProxyType
from typing import Annotated, ClassVar, Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from rasm.image_data.color.views import viewed, working_space

from rasm.addons.commands.calls import Call
from rasm.addons.commands.file_browser import Save
from rasm.addons.commands.operators import Operator
from rasm.addons.commands.results import Done
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.compositing.effects.registration import SceneEffects
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.ownership import Ownership, OwnershipTag, Persistence
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.conditions import Count, JobRunning
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.paths import rna, RnaPath
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.graphs.topology import member_paths
from rasm.rasters.color.lattices import Lattice, LATTICE_SIZES, Shaper
from rasm.rasters.color.processors import color_space, converted
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.rasters.files.luts import LutFormat, LutOutput
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.render_sessions.calibration.lut_cache import STAMPS
from rasm.render_sessions.capture.files import exr_format
from rasm.render_sessions.capture.results import intermediate, INTERMEDIATES
from rasm.render_sessions.previews.runtime import PreviewScene

# --- [VALUES] ---------------------------------------------------------------------------

FORMATS: Final = MappingProxyType({row.name: row for row in (*LutFormat.writable(), *LutFormat.bakeable())})

# --- [TYPES] ----------------------------------------------------------------------------


class LatticeFields(bpy.types.PropertyGroup):
    """Lattice size and node spacing of bake and view install forms."""

    size: Annotated[int, bpy.props.IntProperty(name="Size", description="Nodes along each axis", min=LATTICE_SIZES.start, max=LATTICE_SIZES[-1], default=Lattice().size)]
    spacing: Annotated[str, bpy.props.EnumProperty(name="Shaper", description="Encoding before table", items=enum_items(Shaper), default=type(Lattice().shaper).__name__)]

    def lattice(self) -> Lattice:
        """The lattice described by these fields in its native OCIO shaper."""
        return Lattice(size=self.size, shaper=msgspec.convert({"kind": self.spacing}, Shaper.__value__))


class Baking(LatticeFields):
    """Native bake format and its sampled lattice."""

    format: Annotated[str, bpy.props.EnumProperty(name="Format", items=enum_items((row.name, f"{row.name} (.{row.extension})", "") for row in LutFormat.bakeable()))]

    def writer(self, lattice: Lattice | None = None) -> LutOutput:
        """Returns a writer sampling at the supplied or selected lattice where the native format needs one."""
        form = FORMATS[self.format]
        return LutOutput(format=form, lattice=NOTHING if form in LutFormat.writable() else Some(LatticeFields.lattice(self) if lattice is None else lattice))

    def baked(self, path: Path, sample: Callable[[NDArray[numpy.float32]], Outcome[NDArray[numpy.float32]]], /) -> Outcome[tuple[Path, ...]]:
        """Writes the selected LUT from an operation sampled over the form's lattice."""
        lattice = Baking.lattice(self)
        return lattice.samples().bind(sample).bind(lambda values: Baking.writer(self, lattice).written({path: lattice.transform(values)}))


class Writing(bpy.types.PropertyGroup):
    """Exact transform output in a native matrix-capable format."""

    format: Annotated[str, bpy.props.EnumProperty(name="Format", items=enum_items((row.name, f"{row.name} (.{row.extension})", "") for row in LutFormat.writable()))]

    @property
    def writer(self) -> LutOutput:
        """The selected exact transform writer."""
        return LutOutput(format=FORMATS[self.format])


class ToneView(LatticeFields):
    """Tone entry sampled into a named installed view over a tetrahedral lattice."""

    entry: Annotated[str, bpy.props.EnumProperty(name="Effect", description="Tone entry to sample, the first in stack order by default", items=())]
    view: Annotated[str, bpy.props.StringProperty(name="View", description="Name of the installed view")]
    description: Annotated[str, bpy.props.StringProperty(name="Description", description="Description of the installed view")]


class LutExport(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Strip LUT outputs baked from the active strip's modifiers in its sequencer space."""

    lattices: ClassVar[Ownership[bpy.types.Scene]] = Ownership(kind=bpy.types.Scene, key="lattice", persistence=Persistence.RUNTIME, single=False)
    modifiers: ClassVar[Descriptor] = Descriptor(root=bpy.types.WorkSpace, owner=("sequencer_scene", "sequence_editor", "active_strip"), prop=bpy.types.Strip.bl_rna.properties["modifiers"])

    @cached_property
    def strip_baking(self) -> Operator[Baking]:
        """Command baking the active strip's modifiers."""
        return Operator(
            form=Baking, run=self.bake_strip, condition=Some(Count(collection=self.modifiers) & ~JobRunning(kind="RENDER")), invoke=Some(Save[Baking](extensions=extension)), options=frozenset()
        )

    @contextmanager
    def staged(self, identity: Identity) -> Generator[Outcome[bpy.types.Scene]]:
        """Owns a marked runtime scene, removed on exit on every path."""
        built = self.lattices.acquire(identity.manifest.id, lambda: bpy_call("LUT Lattice", bpy.data.scenes.new, "LUT Lattice"))
        with ExitStack() as scope:
            match built:
                case Ok(scene):
                    scope.callback(bpy.data.scenes.remove, scene)
                    scope.enter_context(intermediate(identity, scene))
                case Error():
                    pass
            yield built

    def sequenced(self, call: Call[Baking], active: bpy.types.Strip, space: str) -> Outcome[Done]:
        """Samples strip modifiers in one sequencer render over their native space."""
        config = PyOpenColorIO.GetCurrentConfig()

        def arranged(scene: bpy.types.Scene, look: Path, size: tuple[int, int], nodes: Path) -> Outcome[None]:
            frame = scene.frame_start
            match scene.sequence_editor_create().strips.new_image(name=nodes.stem, filepath=str(nodes), channel=1, frame_start=frame), scene.sequencer_colorspace_settings:
                case bpy.types.ImageStrip(
                    colorspace_settings=bpy.types.ColorManagedInputColorspaceSettings() as strip_space
                ) as strip, bpy.types.ColorManagedSequencerColorspaceSettings() as sequencer:
                    settings: dict[RnaPath, Value] = {
                        ("render", "resolution_x"): size[0],
                        ("render", "resolution_y"): size[1],
                        ("render", "resolution_percentage"): 100,
                        ("render", "use_sequencer"): True,
                        ("render", "use_compositing"): False,
                        ("render", "filepath"): str(look),
                        ("frame_end",): frame,
                    }
                    written = color_space(config, PyOpenColorIO.ROLE_SCENE_LINEAR).bind(
                        lambda linear: assigned(scene, {**settings, **member_paths(exr_format(linear.getName()).members(("render", "image_settings")))})
                    )
                    return combined(written, assigned(sequencer, {("name",): space}), assigned(strip_space, {("name",): space})).bind(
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

        with self.staged(call.identity) as built, TemporaryDirectory(dir=bpy.app.tempdir or None) as folder:
            return built.bind(lambda scene: Baking.baked(call.properties, call.paths[0], partial(rendered, Path(folder), scene))).map(Done.wrote)

    def bake_strip(self, call: Call[Baking]) -> Outcome[Done]:
        """Bake active strip modifiers in sequencer space."""
        match self.modifiers.owner_of(call.context).to_optional():
            case bpy.types.Strip(id_data=bpy.types.Scene(sequencer_colorspace_settings=bpy.types.ColorManagedSequencerColorspaceSettings(name=space))) as active:
                return self.sequenced(call, active, space)
            case _:
                return Error(Fault.of(Reason.ABSENT, self.modifiers.root, member=rna(self.modifiers.owner)))

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns lattice ownership, read stamps, and the strip bake command."""
        return self.lattices, STAMPS, INTERMEDIATES, self.strip_baking


# --- [OPERATIONS] -----------------------------------------------------------------------


def extension(properties: Baking | Writing) -> tuple[str]:
    """Returns the chosen format's file extension."""
    return (f".{FORMATS[properties.format].extension}",)


def selected(rows: SceneEffects, identity: Identity, scene: bpy.types.Scene, kinds: Option[frozenset[Identifier]] = NOTHING) -> tuple[tuple[bpy.types.SceneCompositorEffect, ...], tuple[Fault, ...]]:
    """Returns render-enabled pointwise entries matching `kinds` (all non-pinned entries when unset) and faults of skipped entries."""
    pinned = frozenset(held.ownership.key for held in rows.pinned)

    def wanted(entry: bpy.types.SceneCompositorEffect) -> bool:
        unpinned = option.of_optional(entry.node_group).bind(partial(OwnershipTag.read, identity.manifest.id)).filter(lambda mark: mark.key in pinned).is_none()
        return unpinned and kinds.map(lambda held: rows.row(identity, entry).filter(lambda row: row.kind in held).is_some()).default_value(value=True)

    checked = tuple((entry, rows.pointwise(identity, entry)) for entry in scene.compositor_effects if entry.enable_for_render and wanted(entry))
    return tuple(entry for entry, read_out in checked if read_out.is_ok()), tuple(fault for _, read_out in checked for fault in read_out.swap().default_value(()))


def closing(rows: SceneEffects, identity: Identity, scene: bpy.types.Scene, entries: Iterable[bpy.types.SceneCompositorEffect], *, formation_kind: Identifier | None = None) -> Option[DisplayView]:
    """Returns the scene view closing `entries` when none already performs display formation."""
    has_formation = formation_kind is not None and any(rows.row(identity, entry).filter(lambda row: row.kind == formation_kind).is_some() for entry in entries)
    return NOTHING if has_formation else Some(viewed(scene))


def bake_chain_lut(
    rows: SceneEffects, call: Call[Baking], *, formation_kind: Identifier | None = None, kinds: Option[frozenset[Identifier]] = NOTHING, preview: PreviewScene | None = None
) -> Outcome[Done]:
    """Samples render-enabled pointwise compositor entries onto a tetrahedral lattice and writes the requested LUT file."""
    sampler = preview if preview is not None else PreviewScene()

    def baked(scene: bpy.types.Scene) -> Outcome[Done]:
        entries, left = selected(rows, call.identity, scene, kinds)
        view = closing(rows, call.identity, scene, entries, formation_kind=formation_kind)
        config, working = PyOpenColorIO.GetCurrentConfig(), working_space()

        def form_values(values: NDArray[numpy.float32]) -> Outcome[NDArray[numpy.float32]]:
            return view.map(lambda held: held.form(config, values, working)).default_value(Ok(values))

        return Baking.baked(call.properties, call.paths[0], lambda plane: sampler.sampled(call.identity, scene, entries, plane).bind(form_values)).map(
            lambda paths: msgspec.structs.replace(Done.wrote(paths), skipped=left)
        )

    return context_member(call.context, bpy.types.Scene).bind(baked)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Baking", "LutExport", "ToneView", "Writing", "bake_chain_lut", "closing", "extension", "selected"]
