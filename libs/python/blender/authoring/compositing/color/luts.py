"""Look-up tables in the compositor: transforms sampled into node tables, stacks of effects sampled into lattices, and files read again once they change."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager
from dataclasses import dataclass, field
from functools import partial
import os
from pathlib import Path
import shutil
from tempfile import TemporaryDirectory
from typing import Annotated, Final, Self

import bpy
from expression import Ok, Option, option, Some
from expression.extra.result import catch
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.compositing.color.transforms import AXES, space_item
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdReference
from rasm.image_data.generated import GeneratedImage
from rasm.image_data.settings import ImageSettings
from rasm.nodes.expressions.matrices import combine_matrix, transform_point
from rasm.nodes.expressions.values import combine_xyz, Expr, math, vector_math
from rasm.nodes.groups.functions import node_group
from rasm.nodes.settings.curves import Points
from rasm.nodes.settings.images import image_texture
from rasm.rasters.color.lattices import Lattice, Logarithmic, Rational, Uniform
from rasm.rasters.color.processors import converted, processor
from rasm.rasters.color.viewing import DisplayView
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash, ContentHash
from rasm.render.previews.fingerprints import content_fingerprint
from rasm.render.previews.scene import PreviewScene

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(frozen=True, slots=True, kw_only=True)
class Sampling:
    """Ordered compositor inputs at a captured scene position and OCIO context."""

    scene: IdReference[bpy.types.Scene]
    entries: tuple[tuple[str, Option[ContentHash]], ...]
    view: Option[DisplayView]
    frame: SceneFrame
    timing: tuple[int, float, int, int]
    config_key: str
    config: PyOpenColorIO.Config = field(compare=False, repr=False)

    @classmethod
    def of(cls, config: PyOpenColorIO.Config, scene: bpy.types.Scene, entries: tuple[bpy.types.SceneCompositorEffect, ...], view: Option[DisplayView]) -> Outcome[Self]:
        """Returns the sampling of the entries at the scene's current frame, faulting where an entry's content fails to capture."""
        return content_fingerprint(entries).map(
            lambda content: cls(
                scene=IdReference.of(scene),
                entries=tuple(zip((entry.name for entry in entries), content, strict=True)),
                view=view,
                frame=SceneFrame.of(scene),
                timing=cls.clock(scene),
                config_key=config.getCacheID(config.getCurrentContext()),
                config=config,
            )
        )

    @property
    def cached(self) -> bool:
        """Whether every entry's content hashed, so an equal later sampling reuses the published result."""
        return all(key.is_some() for _, key in self.entries)

    @staticmethod
    def clock(scene: bpy.types.Scene) -> tuple[int, float, int, int]:
        """Returns the native frame rate and time remapping parameters."""
        render = scene.render
        return render.fps, render.fps_base, render.frame_map_old, render.frame_map_new

    def sampled(self, addon: Addon, pixels: NDArray[numpy.float32], *, preview: PreviewScene | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Renders the pixels through the entries and closes them through the view."""
        runner, config = preview or PreviewScene(), PyOpenColorIO.GetCurrentConfig()

        def resolved(scene: bpy.types.Scene) -> Outcome[NDArray[numpy.float32]]:
            entries = accumulated(
                option.of_optional(scene.compositor_effects.get(name)).to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=name)) for name, _ in self.entries
            )

            def current(chosen: tuple[bpy.types.SceneCompositorEffect, ...]) -> Outcome[NDArray[numpy.float32]]:
                return (
                    content_fingerprint(chosen)
                    .filter_with(lambda keys: keys == tuple(key for _, key in self.entries), lambda _: Fault.of(Reason.UNMET, scene, member="captured compositor entries"))
                    .bind(lambda _: runner.sampled(addon, scene, chosen, pixels, time=self.frame))
                )

            return entries.filter_with(
                lambda _: self.timing == self.clock(scene) and self.config_key == config.getCacheID(config.getCurrentContext()),
                lambda _: Fault.of(Reason.UNMET, scene, member="captured scene timing and color configuration"),
            ).bind(current)

        return self.scene.resolve().bind(resolved).bind(lambda values: self.view.map(lambda view: view.form(self.config, values)).default_value(Ok(values)))


class LutSession:
    """Per-session LUT modification stamps, active OCIO-bypass aliases, and managed temporary alias folder."""

    __slots__ = ("files", "folder")

    def __init__(self, folder: Path) -> None:
        self.folder = folder
        self.files: dict[str, tuple[tuple[int, int, int, int, int], str]] = {}


# --- [VALUES] ---------------------------------------------------------------------------

TILES: Final = Ownership(kind=bpy.types.Image, key="table", persistence=Persistence.USED)

# --- [OPERATIONS] -----------------------------------------------------------------------


def tabled(key: Identifier, name: str, lattice: Lattice, plane: NDArray[numpy.float32], source: Expr, config: PyOpenColorIO.Config) -> Outcome[Expr]:
    """Samples packed outputs at lattice-encoded coordinates."""
    match lattice.shaper:
        case Uniform(low=low, high=high):
            scale = max(abs(low), abs(high))
            encoded = vector_math("DIVIDE", vector_math("SUBTRACT", vector_math("DIVIDE", source, (scale,) * 3), (low / scale,) * 3), (high / scale - low / scale,) * 3)
        case Logarithmic(low=low, span=span):
            tiny = float(numpy.finfo(numpy.float32).tiny)
            encoded = combine_xyz(*(math("MULTIPLY_ADD", math("LOGARITHM", math("MAXIMUM", source[axis] + 2.0**low, tiny), 2.0), 1.0 / span, -low / span) for axis in AXES))
        case Rational():
            positive = vector_math("MAXIMUM", source, (0.0,) * 3)
            encoded = positive / (positive + (1.0,) * 3)

    def sampled_table(data: str) -> Expr:
        image = GeneratedImage(ownership=TILES, content=content_hash(Lattice, lattice, arrays=(plane,)), name=name, pixels=lambda: Ok(Some(plane)), settings=ImageSettings(colorspace=data))
        return tetrahedral(encoded, image_texture(image).keyed(key), float(lattice.size))

    return space_item(config, PyOpenColorIO.ROLE_DATA).map(sampled_table)


@node_group(bpy.types.CompositorNodeTree, key="grades_tetrahedral")
def tetrahedral(encoded: Annotated[Expr, bpy.types.NodeSocketVector], tile: Annotated[Expr, bpy.types.NodeSocketColor], size: Expr | float) -> Mapping[Identifier, Expr]:
    """Tetrahedral interpolation of a packed table tile at encoded coordinates over the table's cube size."""
    limit = size - 1.0
    limits = combine_xyz(limit, limit, limit)
    index = vector_math("MINIMUM", vector_math("MAXIMUM", (0.0, 0.0, 0.0), encoded * limits), limits)
    base = vector_math("FLOOR", index)
    fraction = index - base
    red, green, blue = fraction["X"], fraction["Y"], fraction["Z"]
    ordered = (red > green, green > blue, red > blue)
    unordered = tuple(1.0 - order for order in ordered)
    largest = (ordered[0] * ordered[2], unordered[0] * ordered[1])
    smallest = (unordered[0] * unordered[2], ordered[0] * ordered[1])
    toward, away = combine_xyz(*largest, 1.0 - (largest[0] + largest[1])), combine_xyz(*smallest, 1.0 - (smallest[0] + smallest[1]))
    high, low = vector_math("DOT_PRODUCT", fraction, toward), vector_math("DOT_PRODUCT", fraction, away)
    middle = vector_math("DOT_PRODUCT", fraction, (1.0, 1.0, 1.0)) - high - low
    opposite = vector_math("ADD", base, (1.0, 1.0, 1.0))
    reciprocal = 1.0 / size
    square = reciprocal * reciprocal
    cells: tuple[tuple[Expr | float, ...], ...] = (
        (square, reciprocal, 0.0, square * 0.5),
        (0.0, 0.0, -reciprocal, math("MULTIPLY_ADD", reciprocal, -0.5, 1.0)),
        (0.0, 0.0, 0.0, 1.0),
        (0.0, 0.0, 0.0, 1.0),
    )
    addressing = combine_matrix({(row, column): cell for row, row_cells in enumerate(cells, 1) for column, cell in enumerate(row_cells, 1)})
    vertices = (base, vector_math("MINIMUM", base + toward, limits), vector_math("MINIMUM", opposite - away, limits), vector_math("MINIMUM", opposite, limits))

    def lookup(vertex: Expr, weight: Expr) -> Expr:
        mapped = Expr(
            kind=bpy.types.CompositorNodeMapUV,
            inputs=(("Image", tile), ("UV", transform_point(vertex, addressing)), ("Interpolation", "Nearest"), ("Extension X", "Extend"), ("Extension Y", "Extend")),
            socket="Image",
            socket_type=bpy.types.NodeSocketColor,
        )
        return vector_math("SCALE", mapped, weight)

    terms = tuple(map(lookup, vertices, (1.0 - high, high - middle, middle - low, low)))
    return {"color": sum(terms[1:], terms[0])}


def latticed(key: Identifier, name: str, config: PyOpenColorIO.Config, transform_op: PyOpenColorIO.Transform, lattice: Lattice, source: Expr) -> Outcome[Expr]:
    """Samples a transform with no node form at the lattice's nodes into a tetrahedral table of the straight RGB source."""
    return lattice.samples().bind(lambda samples: converted(config, transform_op, samples)).bind(lambda plane: tabled(key, name, lattice, plane, source, config))


def curved(config: PyOpenColorIO.Config, transform_op: PyOpenColorIO.Transform, domain: tuple[float, float], count: int = 257) -> Outcome[tuple[Points, Points, Points]]:
    """Evaluates an unoptimized OCIO transform on a grey ramp over `domain`, including diagnostic curve values of identity grades."""
    ramp = numpy.linspace(*domain, count, dtype=numpy.float32)

    def tables(built: PyOpenColorIO.Processor) -> tuple[Points, Points, Points]:
        plane = numpy.repeat(ramp[:, None], 3, axis=1)
        if plane.size:
            built.getOptimizedCPUProcessor(PyOpenColorIO.OPTIMIZATION_NONE).applyRGB(plane)
        inputs = tuple(map(float, ramp))
        red, green, blue = (tuple(zip(inputs, map(float, channel))) for channel in plane.T)
        return red, green, blue

    return processor(config, transform_op).map(tables)


@contextmanager
def lut_session(addon: Addon) -> Generator[LutSession]:
    """Holds a session-scoped temporary folder for modified LUT reload aliases until extension unregister."""
    base = bpy.app.tempdir if bpy.app.tempdir and Path(bpy.app.tempdir).is_dir() else None
    with TemporaryDirectory(prefix=f"{addon.manifest.id}_luts_", dir=base) as folder:
        yield LutSession(Path(folder))


def reloaded(addon: Addon, path: str, config: PyOpenColorIO.Config) -> Outcome[str]:
    """Returns a resolved LUT path bypassing OCIO's C++ file cache on disk changes via stamp-keyed session aliases without global cache eviction."""
    resolved, session = Path(bpy.path.abspath(path)).resolve(), STAMPS[addon]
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
        stamp = (status.st_dev, status.st_ino, status.st_mtime_ns, status.st_ctime_ns, status.st_size)
        match session.files.get(name):
            case None:
                session.files[name] = stamp, name
                return Ok(name)
            case previous, active if previous == stamp:
                return Ok(active)
            case _, prior_alias:
                pass
        config.clearProcessorCache()
        alias = session.folder / f"{content_hash(LutSession, name, stamp).hex()}{resolved.suffix}"

        def record(active: str) -> str:
            if prior_alias not in {name, active}:
                Path(prior_alias).unlink(missing_ok=True)
            session.files[name] = stamp, active
            return active

        return link_alias(alias).bind(lambda active: catch(record, exception=OSError)(active).map_error(partial(Fault.of, Reason.UNWRITABLE, alias)))

    return catch(resolved.stat, exception=OSError)().map_error(partial(Fault.of, Reason.UNREADABLE, resolved)).bind(held)


# --- [COMPOSITION] ----------------------------------------------------------------------

STAMPS: Final = Resource[LutSession](made=lut_session)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TILES", "Sampling", "curved", "latticed", "reloaded", "tabled"]
