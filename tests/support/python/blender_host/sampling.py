"""Scene-bound compositor sampling with automatic restoration of runtime data."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass
from importlib import import_module
from types import ModuleType
from typing import Literal, Protocol, TYPE_CHECKING

import bpy
from expression import Some
from expression.collections import seq
import numpy
from numpy.typing import NDArray

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Registration
from rasm.blender_host.telemetry import record_pre_teardown_peak
from rasm.compositing.effects.entries import added_entry
from rasm.compositing.effects.inputs import entered
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Entry, Mix
from rasm.datablocks.ids.blocks import tracked
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.trees.editing import new_group
from rasm.nodes.trees.links import linked_sockets
from rasm.records.faults import accumulated
from rasm.render_sessions.previews.rig import CameraPose
from rasm.render_sessions.previews.runtime import PreviewScene
from rasm.testing.outcomes import settled

if TYPE_CHECKING:
    from rasm.blender_host.plugin import Installed
    from rasm.compositing.effects.registration import SceneEffects

# --- [TYPES] ----------------------------------------------------------------------------


class EffectPlacement(Protocol):
    """Places an installed effect on a supplied scene."""

    def __call__(self, scene: bpy.types.Scene, effect: CompositorEffect, /, *, record: CompositorRecord | None = None, values: Mapping[Key, Value] | None = None) -> bpy.types.SceneCompositorEffect:
        """Places an entry initialized from a record or from the current scene."""
        ...


@dataclass(frozen=True, slots=True, eq=False, repr=False)
class PreviewSampler:
    """A preview service bound to one registration and source scene, including vendored extension modules."""

    identity: Identity
    scene: bpy.types.Scene
    preview: PreviewScene

    @property
    def runtime(self) -> bpy.types.Scene:
        """Reused runtime scene allocated by the preview service."""
        return settled(self.preview.scene.created(self.identity.manifest.id, bpy.data.scenes.new, "Preview"))

    def device(self, device: Literal["CPU", "GPU"], /) -> None:
        """Sets compositor device on the source and reused runtime scene."""
        self.scene.render.compositor_device = device
        self.runtime.render.compositor_device = device

    def __call__(
        self, entries: tuple[bpy.types.SceneCompositorEffect, ...], plane: NDArray[numpy.float32], /, *, alpha: bool = False, viewpoint: CameraPose | bpy.types.Object | None = None
    ) -> NDArray[numpy.float32]:
        """Samples compositor entries, reading alpha through an opaque RGB probe on request."""
        contiguous = numpy.ascontiguousarray(plane, dtype=numpy.float32)

        def rendered(active: tuple[bpy.types.SceneCompositorEffect, ...], /) -> NDArray[numpy.float32]:
            return settled(self.preview.sampled(self.identity, self.scene, active, contiguous, viewpoint=viewpoint))

        match contiguous.shape, alpha:
            case (height, width, 4), True if height and width:
                result = rendered(entries)
                with ExitStack() as cleanup:
                    probe = _alpha_probe(cleanup, self.scene)
                    alpha_plane = rendered((*entries, probe))
                return numpy.concatenate((result[..., :3], alpha_plane[..., :1]), axis=-1)
            case (height, width, channels), _ if height and width and 1 <= channels <= 4:
                return rendered(entries)
            case _:
                raise ValueError(f"Preview plane needs a positive height and width and up to four channels, received {contiguous.shape}")


# --- [OPERATIONS] -----------------------------------------------------------------------


def effect_placement(installed: "Installed", identity: Identity, offered: "SceneEffects", /) -> EffectPlacement:
    """Binds the catalog and the installed entry and input operations once."""
    entry, write = installed.symbol(Entry), installed.symbol(entered)

    def placed(scene: bpy.types.Scene, effect: CompositorEffect, /, *, record: CompositorRecord | None = None, values: Mapping[Key, Value] | None = None) -> bpy.types.SceneCompositorEffect:
        active = settled(offered.placed(identity, scene, effect, entry(settled(effect.seeded(scene)) if record is None else record)))
        return active if values is None else settled(write(identity, active, values).map(lambda _: active))

    return placed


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
    """Samples through the supplied service or one from the registration's SDK and releases newly owned runtime data."""
    identity_module = Identity.__module__
    namespace = next((base.__module__.removesuffix(identity_module) for base in type(identity).__mro__ if base.__module__.endswith(identity_module)), "")
    service: PreviewScene = getattr(import_module(f"{namespace}{PreviewScene.__module__}"), PreviewScene.__name__)() if preview is None else preview
    baseline = frozenset(block.session_uid for block in service.runtime_blocks(identity))

    def release() -> None:
        if created := tuple(block for block in service.runtime_blocks(identity) if block.session_uid not in baseline):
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
            entry = settled(effect.appended(active, scene, Entry(record), scope=Some(scope)))
            with preview_sampler(active, scene, preview=preview) as sample:
                return sample((entry,), pixels)

    return run


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectPlacement", "PreviewSampler", "effect_evaluator", "effect_placement", "preview_sampler"]
