"""Installed Darkroom catalog with its placed look, and the catalog's own preview scene as the compositor sampler."""

from collections.abc import Callable, Iterator, Mapping
from types import ModuleType, SimpleNamespace

import bpy
import pytest

from rasm.blender.data.lifecycle.identity import Identity, Key
from rasm.blender.data.rna.descriptors import Value
from rasm.blender.render.compositor.effects import CompositorEffect
from rasm.blender_host.sampling import preview_sampler, PreviewSampler
from rasm.testing.outcomes import settled

# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="session")
def darkroom(installed: Callable[[str], ModuleType], identity: Identity) -> SimpleNamespace:
    """Uses the installed extension's registration and vendored module identities."""
    chain = installed("catalog").effect_chain
    effects = installed("rasm.blender.render.compositor.effects")
    inputs = installed("rasm.blender.render.compositor.inputs")

    def place(scene: bpy.types.Scene, effect: CompositorEffect, /, *, values: Mapping[Key, Value] | None = None) -> bpy.types.SceneCompositorEffect:
        entry = settled(chain.rows.placed(identity, scene, effect, effects.Entry(settled(effect.seeded(scene)))))
        assert isinstance(entry, bpy.types.SceneCompositorEffect)
        match values:
            case None:
                pass
            case supplied:
                settled(inputs.entered(identity, entry, supplied))
        return entry

    def graded(scene: bpy.types.Scene, /) -> tuple[bpy.types.SceneCompositorEffect, ...]:
        exposure = installed("effects.grade.exposure")
        return (place(scene, exposure.exposure, values={exposure.STOPS.key: 0.5}), place(scene, installed("effects.optics.glare").glare), place(scene, installed("effects.grade.primary").primary))

    return SimpleNamespace(
        identity=identity,
        effects=effects,
        execution=installed("rasm.blender.render.sessions.execution"),
        dispatch=installed("rasm.blender.render.sessions.dispatch"),
        recipes=installed("rasm.blender.render.compositor.recipes"),
        layers=installed("rasm.blender.render.compositor.layers"),
        chain=chain,
        renders=installed("render.workflow"),
        temporal=installed("render.temporal"),
        module=installed,
        place=place,
        graded=graded,
    )


@pytest.fixture
def sampler(darkroom: SimpleNamespace, camera_scene: bpy.types.Scene) -> Iterator[PreviewSampler]:
    """Samples through the preview scene the catalog's tiles render in, whose renders stage every entry, its runtime scenes released after the case."""
    with preview_sampler(darkroom.identity, camera_scene, preview=darkroom.chain.tiles.preview) as active:
        yield active
