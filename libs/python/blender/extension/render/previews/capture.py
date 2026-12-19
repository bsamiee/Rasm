"""Read compositor output and value passes from a temporary OpenEXR file."""

from collections.abc import Callable
from contextlib import ExitStack
from enum import auto, StrEnum
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.color.processors import DisplayView
from rasm.imaging.files.multilayer import Multilayer
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.rendering.outputs import Output

from ...data.ids.ownership import Ownership, Saved
from ...data.ids.references import IdName
from ...data.lifecycle.identity import Identity
from ...nodes.groups import built
from ...nodes.interface import Interface
from ...nodes.reconcile import made
from ...nodes.sockets import DATA_TYPES
from ...nodes.terms import Expr, group_input, typed_mix
from ..compositor.color_ops import COLOR_INPUT, COLOR_RESULT, with_alpha
from ..compositor.entries import added_entry
from ..outputs.file_nodes import FileItem, FileItems
from ..outputs.formats import Colorspace, OutputFormat
from ..outputs.paths import Pathed

# --- [TYPES] ----------------------------------------------------------------------------


class CaptureItem(StrEnum):
    """Image and value passes read from a temporary capture."""

    IMAGE = auto()
    VALUE = auto()
    COVERAGE = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

CAPTURE: Final = Ownership(kind=bpy.types.CompositorNodeTree, key="preview_capture", saved=Saved.NEVER)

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
    """Captures final compositor output and optional AOVs in one render."""
    image = group_input(COLOR_INPUT.key, bpy.types.NodeSocketColor)
    colorspace = bpy.data.colorspace.working_space
    domain = Expr(kind=bpy.types.CompositorNodeBlankImage, inputs=(("Size", size),), socket="Image", socket_type=bpy.types.NodeSocketColor, key=Some("domain"))
    fitted = with_alpha(typed_mix(bpy.types.NodeSocketColor, 1.0, domain, image, blend="MIX"), image["Alpha"])

    def files() -> Outcome[Readback]:
        with TemporaryDirectory(dir=bpy.app.tempdir) as directory, ExitStack() as release:
            passes = value.map(lambda name: {CaptureItem.VALUE: name, CaptureItem.COVERAGE: "Alpha"}).default_value({})
            sources = {CaptureItem.IMAGE: fitted, **{key: Expr(kind=bpy.types.CompositorNodeRLayers, members={"scene": IdName.of(scene)}, socket=socket) for key, socket in passes.items()}}

            def declared(output: OutputFormat) -> Outcome[object]:
                members = msgspec.structs.replace(output, color_mode="RGBA", color_management="OVERRIDE", use_exr_interleave=False, linear_colorspace_settings=Colorspace(name=colorspace)).members((
                    "format",
                ))
                sink = Expr(
                    kind=bpy.types.CompositorNodeOutputFile,
                    inputs=tuple(sources.items()),
                    members={Pathed.directory.path: directory, Pathed.file_name.path: "", **members},
                    content=Some(FileItems(items={key: FileItem(name=key, socket_type=DATA_TYPES[term.socket_type]) for key, term in sources.items()})),
                )
                return (
                    built(CAPTURE.key, Interface(inputs=(COLOR_INPUT,), outputs=(COLOR_RESULT,)), {COLOR_RESULT.key: image.keeping(sink)}, bpy.types.CompositorNodeTree, name=Some("Preview Capture"))
                    .map(lambda graph: msgspec.structs.replace(graph, saved=Saved.NEVER))
                    .bind(lambda graph: made(graph, identity))
                    .bind(lambda tree: added_entry(release, scene, tree))
                )

            def read(item: CaptureItem, *channels: str) -> Outcome[NDArray[numpy.float32]]:
                return Multilayer.read(Path(directory, f"{item}.exr")).bind(lambda file: file.picked(("",), channels))

            def covered(samples: NDArray[numpy.float32], coverage: NDArray[numpy.float32]) -> Option[NDArray[numpy.float32]]:
                mask = coverage[..., 0] > 0.5
                return Some(samples[..., 0][mask] / coverage[..., 0][mask])

            def readback() -> Outcome[Readback]:
                samples = combined(covered, read(CaptureItem.VALUE, "R"), read(CaptureItem.COVERAGE, "R")) if value.is_some() else Ok(NOTHING)
                return combined(lambda plane, values: Readback(plane=plane, colorspace=colorspace, values=values), read(CaptureItem.IMAGE, "R", "G", "B", "A"), samples)

            match value:
                case Some(name):
                    aovs = scene.view_layers[0].aovs
                    aov = aovs.add()
                    release.callback(aovs.remove, aov)
                    aov.name, aov.type = name, "VALUE"
                case _:
                    pass

            return OutputFormat.exr(Output.DATA, layered=False).bind(declared).bind(lambda _: render(scene)).bind(lambda _: readback())

    try:
        return files()
    except OSError as cause:
        return Error(Fault.of(Reason.FAILED, scene, cause))
