"""Scene-bound compositor sampling with automatic restoration of runtime data."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass, field
from types import ModuleType
from typing import Literal, Protocol, TYPE_CHECKING

import bpy
from expression.collections import seq
import numpy
from numpy.typing import NDArray

from rasm.blender.data.ids.ownership import tracked
from rasm.blender.data.lifecycle.identity import Identity, Key
from rasm.blender.data.lifecycle.registration import Registration
from rasm.blender.data.rna.descriptors import Value
from rasm.blender.data.rna.snapshots import Snapshot
from rasm.blender.nodes.sockets import new_group
from rasm.blender.nodes.trees import linked_sockets
from rasm.blender.render.compositor.effects import CompositorEffect, CompositorRecord, Entry, Mix
from rasm.blender.render.compositor.entries import added_entry
from rasm.blender.render.previews.runtime import CameraPose, PreviewScene
from rasm.blender_host.telemetry import record_pre_teardown_peak
from rasm.records.faults import accumulated
from rasm.testing.outcomes import settled

if TYPE_CHECKING:
    from rasm.blender.render.compositor.catalog import OfferedEffects


class EffectPlacement(Protocol):
    """Places an installed effect on a supplied scene."""

    def __call__(self, scene: bpy.types.Scene, effect: CompositorEffect, /, *, record: CompositorRecord | None = None, values: Mapping[Key, Value] | None = None) -> bpy.types.SceneCompositorEffect:
        """Places an entry initialized from a record or from the current scene."""
        ...


def effect_placement(installed: Callable[[str], ModuleType], identity: Identity, offered: "OfferedEffects", /) -> EffectPlacement:
    """Binds the catalog and the installed entry and input operations once."""
    entry = installed("rasm.blender.render.compositor.effects").Entry
    entered = installed("rasm.blender.render.compositor.inputs").entered

    def placed(scene: bpy.types.Scene, effect: CompositorEffect, /, *, record: CompositorRecord | None = None, values: Mapping[Key, Value] | None = None) -> bpy.types.SceneCompositorEffect:
        active = settled(offered.placed(identity, scene, effect, entry(settled(effect.seeded(scene)) if record is None else record)))
        return active if values is None else settled(entered(identity, active, values).map(lambda _: active))

    return placed


@dataclass(frozen=True, slots=True, eq=False)
class PreviewSampler:
    """A preview service bound to one registration and source scene, including vendored extension modules."""

    identity: Identity = field(compare=False, repr=False)
    scene: bpy.types.Scene = field(compare=False, repr=False)
    preview: PreviewScene = field(compare=False, repr=False)

    # --- [DEVICE]

    @property
    def runtime(self) -> bpy.types.Scene:
        """Reused runtime scene allocated by the preview service."""
        return settled(self.preview.scene.created(self.identity, bpy.data.scenes.new, "Preview"))

    def device(self, device: Literal["CPU", "GPU"], /) -> None:
        """Sets compositor device on the source and reused runtime scene."""
        self.scene.render.compositor_device = device
        self.runtime.render.compositor_device = device

    # --- [SAMPLE]

    def _rendered(self, entries: tuple[bpy.types.SceneCompositorEffect, ...], plane: NDArray[numpy.float32], viewpoint: CameraPose | bpy.types.Object | None, /) -> NDArray[numpy.float32]:
        return settled(self.preview.sampled(self.identity, self.scene, entries, plane, viewpoint=viewpoint))

    def __call__(
        self, entries: tuple[bpy.types.SceneCompositorEffect, ...], plane: NDArray[numpy.float32], /, *, alpha: bool = False, viewpoint: CameraPose | bpy.types.Object | None = None
    ) -> NDArray[numpy.float32]:
        """Samples compositor entries, reading alpha through an opaque RGB probe on request."""
        contiguous = numpy.ascontiguousarray(plane, dtype=numpy.float32)
        match contiguous.shape, alpha:
            case (height, width, 4), True if height and width:
                result = self._rendered(entries, contiguous, viewpoint)
                with ExitStack() as cleanup:
                    probe = _alpha_probe(cleanup, self.scene)
                    alpha_plane = self._rendered((*entries, probe), contiguous, viewpoint)
                return numpy.concatenate((result[..., :3], alpha_plane[..., :1]), axis=-1)
            case (height, width, channels), _ if height and width and 1 <= channels <= 4:
                return self._rendered(entries, contiguous, viewpoint)
            case _:
                raise ValueError(f"Preview plane needs a positive height and width and up to four channels, received {contiguous.shape}")


def _alpha_probe(scope: ExitStack, scene: bpy.types.Scene, /) -> bpy.types.SceneCompositorEffect:
    tree = settled(tracked(scope, bpy.data.node_groups.remove, new_group(bpy.types.CompositorNodeTree, "Alpha Probe")))

    def colored(direction: Literal["INPUT", "OUTPUT"], /) -> None:
        socket = tree.interface.new_socket(name="Image", in_out=direction)
        settled(Snapshot.of(type(socket), {("socket_type",): bpy.types.NodeSocketColor.__name__}).apply(socket).outcome)

    seq.iter(colored)(("INPUT", "OUTPUT"))
    source = tree.nodes.new(bpy.types.NodeGroupInput.__name__)
    separate = tree.nodes.new(bpy.types.CompositorNodeSeparateColor.__name__)
    combine = tree.nodes.new(bpy.types.CompositorNodeCombineColor.__name__)
    target = tree.nodes.new(bpy.types.NodeGroupOutput.__name__)
    opacity = separate.outputs["Alpha"]
    links = ((source.outputs["Image"], separate.inputs["Image"]), *((opacity, combine.inputs[channel]) for channel in ("Red", "Green", "Blue")), (combine.outputs["Image"], target.inputs["Image"]))
    settled(accumulated(linked_sockets(tree, output, input_socket) for output, input_socket in links))
    return settled(added_entry(scope, scene, tree))


@contextmanager
def preview_sampler(identity: Identity, scene: bpy.types.Scene, /, *, preview: PreviewScene | None = None) -> Generator[PreviewSampler]:
    """Samples through the supplied or a fresh preview service and releases its newly owned runtime data."""
    service = PreviewScene() if preview is None else preview
    baseline = frozenset(block.session_uid for block in service.runtime_blocks(identity))

    def release() -> None:
        match tuple(block for block in service.runtime_blocks(identity) if block.session_uid not in baseline):
            case ():
                pass
            case created:
                bpy.data.batch_remove(ids=created)

    with ExitStack() as cleanup:
        cleanup.callback(release)
        cleanup.callback(record_pre_teardown_peak)
        yield PreviewSampler(identity=identity, scene=scene, preview=service)


def effect_evaluator(addon: ModuleType, scene: bpy.types.Scene, /) -> Callable[[CompositorRecord, NDArray[numpy.float32], Mix], NDArray[numpy.float32]]:
    """Evaluates a single compositor effect through its scoped registration and preview service."""
    preview = PreviewScene()

    def run(record: CompositorRecord, pixels: NDArray[numpy.float32], mix: Mix = Mix.REPLACE) -> NDArray[numpy.float32]:
        effect = CompositorEffect(type(record), mix=mix)
        with Registration(addon.__name__, (preview, effect)).opened() as entered, ExitStack() as scope:
            active = settled(entered)
            sample = scope.enter_context(preview_sampler(active, scene, preview=preview))
            entry = settled(effect.appended(active, scene, Entry(record)))
            scope.callback(scene.compositor_effects.remove, entry)
            return sample((entry,), pixels)

    return run


__all__ = ["EffectPlacement", "PreviewSampler", "effect_evaluator", "effect_placement", "preview_sampler"]
