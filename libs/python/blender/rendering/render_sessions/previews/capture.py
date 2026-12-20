"""Read compositor output and value passes from a temporary OpenEXR file."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Self

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.color.transforms import COLOR_INPUT, COLOR_RESULT, with_alpha
from rasm.compositing.effects.entries import added_entry
from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.blocks import tracked
from rasm.datablocks.ids.ownership import Saved
from rasm.datablocks.ids.references import IdName
from rasm.nodes.expressions.placement import group_input
from rasm.nodes.expressions.terms import Expr, typed_mix
from rasm.nodes.graphs.groups import build_group
from rasm.nodes.interfaces.declarations import Interface
from rasm.nodes.interfaces.sockets import DATA_TYPES
from rasm.nodes.trees.reconciliation import install_group
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.render_jobs.outputs import Output
from rasm.render_outputs.files.nodes import FileItem, FileItems
from rasm.render_outputs.formats.images import Colorspace, OutputFormat
from rasm.render_outputs.paths.templates import Pathed

# --- [MODELS] ---------------------------------------------------------------------------


class Readback(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Associated compositor output and value samples from covered pixels."""

    plane: NDArray[numpy.float32]
    colorspace: str
    values: Option[NDArray[numpy.float32]] = NOTHING

    @property
    def uniform(self) -> Option[float]:
        """Mean of the samples where their range is within a thousandth of their magnitude."""
        return self.values.filter(lambda held: held.size > 0 and float(numpy.ptp(held)) <= 1e-3 * max(1.0, float(numpy.abs(held).max()))).map(lambda held: float(held.mean()))

    def formed(self, view: DisplayView, config: PyOpenColorIO.Config) -> Outcome[Self]:
        """Applies a display view to the captured pixels."""
        return view.image(config, self.plane, self.colorspace).map(lambda image: msgspec.structs.replace(self, plane=image.pixels, colorspace=image.colorspace))


# --- [OPERATIONS] -----------------------------------------------------------------------


def capture(identity: Identity, render: Callable[[bpy.types.Scene], Outcome[object]], scene: bpy.types.Scene, /, *, size: tuple[int, int], value: Option[str]) -> Outcome[Readback]:
    """Captures final compositor output and optional value and coverage passes in one render."""
    image = group_input(COLOR_INPUT.key, bpy.types.NodeSocketColor)
    colorspace = bpy.data.colorspace.working_space
    domain = Expr(kind=bpy.types.CompositorNodeBlankImage, inputs=(("Size", size),), socket="Image", socket_type=bpy.types.NodeSocketColor, key=Some("domain"))
    fitted = with_alpha(typed_mix(bpy.types.NodeSocketColor, 1.0, domain, image, blend="MIX"), image["Alpha"])

    try:
        with TemporaryDirectory(dir=bpy.app.tempdir) as directory, ExitStack() as release:
            aovs = scene.view_layers[0].aovs

            def added(name: str) -> Outcome[dict[str, Expr]]:
                def named(aov: bpy.types.AOV) -> dict[str, Expr]:
                    aov.name, aov.type = name, "VALUE"
                    return {key: Expr(kind=bpy.types.CompositorNodeRLayers, members={"scene": IdName.of(scene)}, socket=socket) for key, socket in (("value", name), ("coverage", "Alpha"))}

                return tracked(release, aovs.remove, catch(aovs.add, exception=RuntimeError)().map_error(partial(Fault.of, HostReason.REFUSED, scene, member=name))).map(named)

            def attached(output: OutputFormat, passes: dict[str, Expr]) -> Outcome[bpy.types.SceneCompositorEffect]:
                sources = {"image": fitted, **passes}
                fmt = msgspec.structs.replace(output, color_mode="RGBA", color_management="OVERRIDE", use_exr_interleave=False, linear_colorspace_settings=Colorspace(name=colorspace))
                sink = Expr(
                    kind=bpy.types.CompositorNodeOutputFile,
                    inputs=tuple(sources.items()),
                    members={Pathed.directory.path: directory, Pathed.file_name.path: "", **fmt.members(("format",))},
                    content=Some(FileItems(items={key: FileItem(name=key, socket_type=DATA_TYPES[term.socket_type]) for key, term in sources.items()})),
                )
                group = build_group("preview_capture", Interface(inputs=(COLOR_INPUT,), outputs=(COLOR_RESULT,)), {COLOR_RESULT.key: image.keeping(sink)}, bpy.types.CompositorNodeTree)
                tree = group.bind(lambda graph: install_group(msgspec.structs.replace(graph, saved=Saved.NEVER, single=False), identity.manifest.id))
                return tracked(release, bpy.data.node_groups.remove, tree).bind(partial(added_entry, release, scene))

            def read(item: str, *channels: str) -> Outcome[NDArray[numpy.float32]]:
                return Multilayer.read(Path(directory, f"{item}.exr")).bind(lambda file: file.picked(("",), channels))

            def readback(_: object) -> Outcome[Readback]:
                samples = value.map(lambda _: combined(_covered, read("value", "R"), read("coverage", "R"))).default_with(lambda: Ok(NOTHING))
                return combined(lambda plane, values: Readback(plane=plane, colorspace=colorspace, values=values), read("image", "R", "G", "B", "A"), samples)

            return OutputFormat.exr(Output.DATA, layered=False).bind(lambda output: value.map(added).default_value(Ok({})).bind(partial(attached, output))).bind(lambda _: render(scene)).bind(readback)
    except OSError as cause:
        return Error(Fault.of(Reason.FAILED, scene, cause))


def _covered(samples: NDArray[numpy.float32], coverage: NDArray[numpy.float32], /) -> Option[NDArray[numpy.float32]]:
    alpha = coverage[..., 0]
    mask = alpha > 0.5
    return Some(samples[..., 0][mask] / alpha[mask])


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["Readback", "capture"]
