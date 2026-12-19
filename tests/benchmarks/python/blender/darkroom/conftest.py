"""Installed Darkroom services and shared studio inputs for host benchmarks."""

from collections.abc import Callable, Iterator
from functools import partial
from pathlib import Path
from types import ModuleType

import bpy
from numpy import float32
from numpy.typing import NDArray
import pytest

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.render.compositor.catalog import OfferedEffects
from rasm.blender.render.compositor.stack_editor import LayerStackExtension
from rasm.blender.render.compositor.stacks import LayerStackService
from rasm.blender.render.previews.tiles import EffectTiles
from rasm.blender.render.sessions.execution import RenderCall
from rasm.blender.render.sessions.staging import StagedRender
from rasm.blender_host.pixels import read_exr
from rasm.blender_host.sampling import effect_placement, EffectPlacement, preview_sampler, PreviewSampler
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="session")
def offered(installed: Callable[[str], ModuleType]) -> OfferedEffects:
    """Returns the installed catalog's effect definitions and placement service."""
    rows: OfferedEffects = installed("catalog").effect_chain.rows
    return rows


@pytest.fixture
def place(installed: Callable[[str], ModuleType], offered: OfferedEffects, identity: Identity) -> EffectPlacement:
    """Binds effect placement to the installed registration."""
    return effect_placement(installed, identity, offered)


@pytest.fixture
def studio_grade(installed: Callable[[str], ModuleType], place: EffectPlacement, camera_scene: bpy.types.Scene) -> Callable[[], tuple[bpy.types.SceneCompositorEffect, ...]]:
    """Returns the exposure, glare and primary grade shared by the two studio renders."""
    exposure = installed("effects.grade.exposure")
    effects = (installed("effects.optics.glare").glare, installed("effects.grade.primary").primary)
    placed = partial(place, camera_scene)
    return lambda: (placed(exposure.exposure, values={exposure.STOPS.key: 0.5}), *map(placed, effects))


@pytest.fixture
def render_studio(installed: Callable[[str], ModuleType], identity: Identity, camera_scene: bpy.types.Scene) -> Callable[[], frozenset[str]]:
    """Binds a still render using the installed catalog's staged renderer."""
    render: StagedRender = installed("catalog").effect_chain.render
    call: RenderCall = installed("rasm.blender.render.sessions.execution").RenderCall(review=False)
    return lambda: settled(render.rendered(identity, camera_scene, call))


@pytest.fixture
def capture_exr(camera_scene: bpy.types.Scene, tmp_path: Path) -> Callable[[], NDArray[float32]]:
    """Read the staged render in scene-linear color through Blender's native EXR writer."""
    path = tmp_path / "studio.exr"

    def capture() -> NDArray[float32]:
        image = next(image for image in bpy.data.images if image.type == "RENDER_RESULT")
        image.save_render(str(path), scene=camera_scene)
        return read_exr(path)

    return capture


@pytest.fixture
def tiles(installed: Callable[[str], ModuleType]) -> EffectTiles:
    """Returns the catalog's tile renderer and its preview scene."""
    service: EffectTiles = installed("catalog").effect_chain.tiles
    return service


@pytest.fixture
def stacks(installed: Callable[[str], ModuleType], identity: Identity) -> LayerStackService:
    """Binds the catalog's layer stacks for the installed extension."""
    extension: LayerStackExtension = installed("catalog").effect_chain.stacks
    return settled(extension.bound(identity))


@pytest.fixture
def sampler(identity: Identity, camera_scene: bpy.types.Scene, tiles: EffectTiles) -> Iterator[PreviewSampler]:
    """Samples through the same preview scene the catalog's tiles render in."""
    with preview_sampler(identity, camera_scene, preview=tiles.preview) as active:
        yield active
