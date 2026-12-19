"""LUT formats, tetrahedral lattice export delegating to `rasm.imaging.color.luts`, compositor chain LUT baking, tone views, strip bakes, and targeted cache invalidation on reload."""

from collections.abc import Generator, Iterable, Sequence
from contextlib import contextmanager, ExitStack
from functools import cached_property, partial
import hashlib
import os
from pathlib import Path
import shutil
from tempfile import TemporaryDirectory
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, Protocol

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.color.luts import Lattice, LATTICE_SIZES, LutFormat, LutOutput, Shaper
from rasm.imaging.color.processors import converted, DisplayView
from rasm.imaging.files.images import ImageFile, read_file, Storage
from rasm.records import accumulated, Fault, Outcome, paired, Reason

from ...commands.invocations import Save
from ...commands.operators import Call, called, Done, Operator
from ...data.ids.ownership import Mark, Ownership, Saved
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Resource
from ...data.rna.conditions import Count, Job
from ...data.rna.descriptors import Descriptor, Value
from ...data.rna.paths import rna, RnaPath, rooted
from ...data.rna.properties import case_choices, choices
from ...data.rna.snapshots import assigned, Snapshot
from ...nodes.graph import member_paths
from ..outputs.formats import OutputFormat
from ..outputs.results import intermediate, INTERMEDIATES
from ..previews.runtime import PreviewScene
from .buffers import invalidate_processor_cache
from .spaces import viewed

# --- [TYPES] ----------------------------------------------------------------------------


class OwnedKey(Protocol):
    """Minimal ownership descriptor carrying only its ownership key."""

    @property
    def key(self) -> Key:
        """Ownership key."""
        ...


class PinnedRef(Protocol):
    """Minimal pinned-entry protocol carrying its ownership key."""

    @property
    def ownership(self) -> OwnedKey:
        """Group tree ownership descriptor for this pinned entry."""
        ...


class RowRef(Protocol):
    """Minimal offered-effect protocol carrying its unique record kind key."""

    @property
    def kind(self) -> Key:
        """Unique effect kind key."""
        ...


class EffectCatalog(Protocol):
    """Minimal compositor effect catalog interface for LUT selection and chain baking without coupling to compositor modules."""

    @property
    def pinned(self) -> Sequence[PinnedRef]:
        """Pinned compositor entries excluded from user LUT bakes."""
        ...

    def row(self, identity: Identity, entry: bpy.types.SceneCompositorEffect) -> Option[RowRef]:
        """Resolves the catalog effect definition owning `entry`, Nothing for user groups."""
        ...

    def pointwise(self, identity: Identity, entry: bpy.types.SceneCompositorEffect) -> Outcome[object]:
        """Validates whether `entry` is pointwise-compatible for LUT sampling."""
        ...


# --- [CONSTANTS] ------------------------------------------------------------------------

FORMATS: Final = MappingProxyType({row.name: row for row in (*LutFormat.writable(), *LutFormat.bakeable())})

# --- [MODELS] ---------------------------------------------------------------------------


class LatticeFields(bpy.types.PropertyGroup):
    """Lattice size and node spacing of bake and view install forms."""

    size: Annotated[int, bpy.props.IntProperty(name="Size", description="Nodes along each axis", min=LATTICE_SIZES.start, max=LATTICE_SIZES[-1], default=Lattice().size)]
    spacing: Annotated[str, bpy.props.EnumProperty(name="Shaper", description="Encoding before table", items=case_choices(Shaper), default=type(Lattice().shaper).__name__)]


class Baking(LatticeFields):
    """Native bake format and its sampled lattice."""

    format: Annotated[str, bpy.props.EnumProperty(name="Format", items=choices((row.name, f"{row.name} (.{row.extension})", "") for row in LutFormat.bakeable()))]


class Writing(bpy.types.PropertyGroup):
    """Exact transform output in a native matrix-capable format."""

    format: Annotated[str, bpy.props.EnumProperty(name="Format", items=choices((row.name, f"{row.name} (.{row.extension})", "") for row in LutFormat.writable()))]


class ToneView(LatticeFields):
    """Tone entry sampled into a named installed view over a tetrahedral lattice."""

    entry: Annotated[str, bpy.props.EnumProperty(name="Effect", description="Tone entry to sample, the first in stack order by default", items=())]
    view: Annotated[str, bpy.props.StringProperty(name="View", description="Name of the installed view")]
    description: Annotated[str, bpy.props.StringProperty(name="Description", description="Description of the installed view")]


class LutExport(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Strip LUT outputs baked from the active strip's modifiers in its sequencer space."""

    lattices: ClassVar[Ownership[bpy.types.Scene]] = Ownership(kind=bpy.types.Scene, key="lattice", saved=Saved.NEVER, single=False)
    modifiers: ClassVar[Descriptor] = Descriptor(root=bpy.types.WorkSpace, owner=("sequencer_scene", "sequence_editor", "active_strip"), prop=bpy.types.Strip.bl_rna.properties["modifiers"])

    @cached_property
    def strip_baking(self) -> Operator[Baking]:
        """Command baking the active strip's modifiers."""
        return Operator(form=Baking, run=self.bake_strip, condition=Some(Count(collection=self.modifiers) & Job(kind="RENDER")), invoke=Some(Save[Baking](extensions=extension)), options=frozenset())

    @contextmanager
    def staged(self, identity: Identity) -> Generator[Outcome[bpy.types.Scene]]:
        """Owns a marked runtime scene, removed on exit on every path."""
        built = self.lattices.created(identity, bpy.data.scenes.new, "LUT Lattice")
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
        lattice = lattice_of(call.properties)

        def arranged(scene: bpy.types.Scene, nodes: Path, look: Path) -> Outcome[None]:
            match scene.sequence_editor_create().strips.new_image(name="Lattice", filepath=str(nodes), channel=1, frame_start=1), scene.sequencer_colorspace_settings:
                case bpy.types.ImageStrip(
                    colorspace_settings=bpy.types.ColorManagedInputColorspaceSettings() as strip_space
                ) as strip, bpy.types.ColorManagedSequencerColorspaceSettings() as sequencer:
                    settings: dict[RnaPath, Value] = {
                        ("render", "resolution_x"): lattice.size**2,
                        ("render", "resolution_y"): lattice.size,
                        ("render", "resolution_percentage"): 100,
                        ("render", "use_sequencer"): True,
                        ("render", "use_compositing"): False,
                        ("render", "filepath"): str(look),
                        **member_paths(OutputFormat(media_type="IMAGE", file_format="OPEN_EXR", color_depth="32").members(("render", "image_settings"))),
                        ("frame_start",): 1,
                        ("frame_end",): 1,
                    }
                    return paired(assigned(scene, settings), assigned(sequencer, {("name",): space}), assigned(strip_space, {("name",): space})).bind(
                        lambda _: accumulated(
                            Snapshot.capture(modifier).bind(lambda snapshot: snapshot.apply(strip.modifiers.new(name=modifier.name, type=modifier.type)).outcome) for modifier in active.modifiers
                        ).map(lambda _: None)
                    )
                case strip, _:
                    return Error(Fault.of(Reason.ABSENT, strip, member="colorspace_settings"))

        def rendered(scene: bpy.types.Scene, config: PyOpenColorIO.Config, folder: Path) -> Outcome[ImageFile]:
            return (
                lattice
                .samples()
                .bind(lambda plane: ImageFile(pixels=plane, colorspace=space).written(folder / "nodes.exr", Storage(), {}, config))
                .bind(lambda nodes: arranged(scene, nodes, folder / "look"))
                .bind(lambda _: called(bpy.ops.render.render, {"scene": scene.name, "animation": True}))
                .bind(lambda _: read_file(Path(scene.render.frame_path(frame=1)), config))
            )

        def tabled(config: PyOpenColorIO.Config, look: ImageFile) -> Outcome[PyOpenColorIO.GroupTransform]:
            return converted(config, PyOpenColorIO.ColorSpaceTransform(src=look.colorspace, dst=space), numpy.ascontiguousarray(look.pixels[..., :3])).map(lattice.transform)

        config = PyOpenColorIO.GetCurrentConfig()
        with self.staged(call.identity) as built, TemporaryDirectory(dir=bpy.app.tempdir) as folder:
            return (
                built
                .bind(lambda scene: rendered(scene, config, Path(folder)))
                .bind(lambda look: tabled(config, look))
                .bind(lambda transform: output(call.properties).written({call.paths[0]: transform}))
                .map(Done.wrote)
            )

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


# --- [SERVICES] -------------------------------------------------------------------------


class LutSession(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Per-session LUT modification stamps, active OCIO-bypass aliases, and managed temporary alias folder."""

    folder: Path
    stamps: dict[str, tuple[int, int]]
    aliases: dict[str, str]


@contextmanager
def lut_session(identity: Identity) -> Generator[LutSession]:
    """Holds a session-scoped temporary folder for modified LUT reload aliases until extension unregister."""
    base = bpy.app.tempdir if bpy.app.tempdir and Path(bpy.app.tempdir).is_dir() else None
    with TemporaryDirectory(prefix=f"{identity.manifest.id}_luts_", dir=base) as folder:
        yield LutSession(folder=Path(folder), stamps={}, aliases={})


STAMPS: Final = Resource[LutSession](made=lut_session)

# --- [OPERATIONS] -----------------------------------------------------------------------


def lattice_of(fields: LatticeFields) -> Lattice:
    """Returns the tetrahedral lattice `fields` chooses, delegating to `rasm.imaging.color.luts.Lattice`."""
    return Lattice(size=fields.size, shaper=msgspec.convert({"kind": fields.spacing}, Shaper.__value__))


def output(properties: Baking) -> LutOutput:
    """Returns the exact writer of a format `GroupTransform` writes, else a bake at the form's lattice."""
    row = FORMATS[properties.format]
    return LutOutput(format=row, lattice=NOTHING if row in LutFormat.writable() else Some(lattice_of(properties)))


def extension(properties: Baking | Writing) -> tuple[str]:
    """Returns the chosen format's file extension."""
    return (f".{FORMATS[properties.format].extension}",)


def selected(rows: EffectCatalog, identity: Identity, scene: bpy.types.Scene, kinds: Option[frozenset[Key]] = NOTHING) -> tuple[tuple[bpy.types.SceneCompositorEffect, ...], tuple[Fault, ...]]:
    """Returns render-enabled pointwise entries matching `kinds` (all non-pinned entries when unset) and faults of skipped entries."""
    pinned = frozenset(held.ownership.key for held in rows.pinned)

    def wanted(entry: bpy.types.SceneCompositorEffect) -> bool:
        unpinned = option.of_optional(entry.node_group).bind(partial(Mark.read, identity)).filter(lambda mark: mark.key in pinned).is_none()
        return unpinned and kinds.map(lambda held: rows.row(identity, entry).filter(lambda row: row.kind in held).is_some()).default_value(value=True)

    checked = tuple((entry, rows.pointwise(identity, entry)) for entry in scene.compositor_effects if entry.enable_for_render and wanted(entry))
    return tuple(entry for entry, read_out in checked if read_out.is_ok()), tuple(fault for _, read_out in checked for fault in read_out.swap().default_value(()))


def closing(rows: EffectCatalog, identity: Identity, scene: bpy.types.Scene, entries: Iterable[bpy.types.SceneCompositorEffect], *, formation_kind: Key | None = None) -> Option[DisplayView]:
    """Returns the scene view closing `entries` when none already performs display formation."""
    has_formation = formation_kind is not None and any(rows.row(identity, entry).filter(lambda row: row.kind == formation_kind).is_some() for entry in entries)
    return NOTHING if has_formation else Some(viewed(scene))


def bake_chain_lut(rows: EffectCatalog, call: Call[Baking], *, formation_kind: Key | None = None, kinds: Option[frozenset[Key]] = NOTHING, preview: PreviewScene | None = None) -> Outcome[Done]:
    """Samples render-enabled pointwise compositor entries onto a tetrahedral lattice and writes the requested LUT file."""
    lattice = lattice_of(call.properties)
    sampler = preview if preview is not None else PreviewScene()

    def baked(scene: bpy.types.Scene) -> Outcome[Done]:
        entries, left = selected(rows, call.identity, scene, kinds)
        view = closing(rows, call.identity, scene, entries, formation_kind=formation_kind)

        def form_values(values: NDArray[numpy.float32]) -> Outcome[NDArray[numpy.float32]]:
            return view.map(lambda held: held.form(PyOpenColorIO.GetCurrentConfig(), values)).default_value(Ok(values))

        return (
            lattice
            .samples()
            .bind(lambda plane: sampler.sampled(call.identity, scene, entries, plane))
            .bind(form_values)
            .bind(lambda values: output(call.properties).written({call.paths[0]: lattice.transform(values)}))
            .map(lambda paths: Done(notes=Done.wrote(paths).notes, skipped=left))
        )

    return rooted(bpy.types.Scene, call.context).bind(baked)


def reloaded(identity: Identity, path: str, config: PyOpenColorIO.Config) -> Outcome[str]:
    """Returns a resolved LUT path bypassing OCIO's C++ file cache on disk changes via stamp-keyed session aliases without global cache eviction."""
    resolved, session = Path(bpy.path.abspath(path)).resolve(), STAMPS[identity]
    name = str(resolved)

    def link_alias(alias: Path) -> Outcome[str]:
        if alias.exists():
            return Ok(str(alias))
        return (
            catch(os.symlink, exception=OSError)(resolved, alias)
            .or_else_with(lambda _: catch(os.link, exception=OSError)(resolved, alias))
            .or_else_with(lambda _: catch(shutil.copy2, exception=OSError)(resolved, alias))
            .map(lambda _: str(alias))
            .map_error(partial(Fault.of, Reason.UNWRITABLE, alias))
        )

    def held(status: os.stat_result) -> Outcome[str]:
        stamp = (status.st_mtime_ns, status.st_size)
        if name not in session.stamps:
            session.stamps[name] = stamp
            session.aliases[name] = name
            return Ok(name)
        if session.stamps[name] == stamp:
            return Ok(session.aliases[name])
        prior_alias = session.aliases.get(name)
        invalidate_processor_cache(path=name)
        if prior_alias is not None and prior_alias != name:
            invalidate_processor_cache(path=prior_alias)
        config.clearProcessorCache()
        digest = hashlib.blake2b(f"{name}\0{stamp[0]}\0{stamp[1]}".encode(), digest_size=12).hexdigest()
        alias = session.folder / f"{digest}{resolved.suffix}"

        def record(active: str) -> str:
            if prior_alias is not None and prior_alias not in {name, active}:
                Path(prior_alias).unlink(missing_ok=True)
            session.stamps[name] = stamp
            session.aliases[name] = active
            return active

        return link_alias(alias).map(record)

    return catch(resolved.stat, exception=OSError)().map_error(partial(Fault.of, Reason.UNREADABLE, resolved)).bind(held)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "FORMATS",
    "Baking",
    "EffectCatalog",
    "LatticeFields",
    "LutExport",
    "OwnedKey",
    "PinnedRef",
    "RowRef",
    "ToneView",
    "Writing",
    "bake_chain_lut",
    "closing",
    "extension",
    "lattice_of",
    "output",
    "reloaded",
    "selected",
]
