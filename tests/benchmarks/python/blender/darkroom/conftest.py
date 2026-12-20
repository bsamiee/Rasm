"""Installed Darkroom services and shared studio inputs for host benchmarks."""

from collections.abc import Callable, Iterator
from functools import partial
from pathlib import Path

import bpy
from numpy import float32
from numpy.typing import NDArray
import pytest

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.pixels import read_exr
from rasm.blender_host.plugin import Installed
from rasm.blender_host.sampling import effect_placement, EffectPlacement, preview_sampler, PreviewSampler
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.stacks.registration import LayerStacks
from rasm.compositing.stacks.service import LayerStackService
from rasm.render_sessions.execution.render import RenderCall
from rasm.render_sessions.staging.render import StagedRender
from rasm.render_sessions.tiles.previews import EffectTiles
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="session")
def offered(installed: Installed) -> SceneEffects:
    """Returns the installed effect catalog."""
    rows: SceneEffects = installed("catalog").effect_chain.rows
    return rows


@pytest.fixture(scope="session")
def place(installed: Installed, offered: SceneEffects, identity: Identity) -> EffectPlacement:
    """Binds effect placement to the installed registration."""
    return effect_placement(installed, identity, offered)


@pytest.fixture(scope="session")
def exposed(installed: Installed, place: EffectPlacement) -> Callable[[bpy.types.Scene, float], bpy.types.SceneCompositorEffect]:
    """Places the installed exposure with a caller's scene-linear gain in stops."""
    exposure = installed("effects.grade.exposure")
    effect, key = exposure.exposure, exposure.STOPS.key
    return lambda scene, stops: place(scene, effect, values={key: stops})


@pytest.fixture
def studio_grade(
    exposed: Callable[[bpy.types.Scene, float], bpy.types.SceneCompositorEffect], offered: SceneEffects, place: EffectPlacement, camera_scene: bpy.types.Scene
) -> Callable[[], tuple[bpy.types.SceneCompositorEffect, ...]]:
    """Returns the exposure, glare and primary grade shared by the studio renders."""
    placed = partial(place, camera_scene)
    effects = (offered.keyed["glare"], offered.keyed["primary"])
    return lambda: (exposed(camera_scene, 0.5), *map(placed, effects))


@pytest.fixture
def render_studio(installed: Installed, identity: Identity, camera_scene: bpy.types.Scene) -> Callable[[], frozenset[str]]:
    """Binds a still render using the installed catalog's staged renderer."""
    render: StagedRender = installed("catalog").effect_chain.render
    call: RenderCall = installed("rasm.render_sessions.execution.render").RenderCall(review=False)
    return lambda: settled(render.rendered(identity, camera_scene, call))


@pytest.fixture
def capture_exr(camera_scene: bpy.types.Scene, tmp_path: Path) -> Callable[[], NDArray[float32]]:
    """Read the staged render in scene-linear color through Blender's native EXR writer."""
    camera_scene.render.image_settings.file_format = "OPEN_EXR"
    path = tmp_path / "studio.exr"

    def capture() -> NDArray[float32]:
        image = camera_scene.render_image
        assert image is not None
        image.save_render(str(path), scene=camera_scene)
        return read_exr(path)

    return capture


@pytest.fixture(scope="session")
def tiles(installed: Installed) -> EffectTiles:
    """Returns the catalog's tile renderer and its preview scene."""
    service: EffectTiles = installed("catalog").effect_chain.tiles
    return service


@pytest.fixture
def stacks(installed: Installed, identity: Identity) -> LayerStackService:
    """Binds the catalog's layer stacks for the installed extension."""
    declaration: LayerStacks = installed("catalog").effect_chain.stacks
    return settled(declaration.bound(identity))


@pytest.fixture
def sampler(identity: Identity, camera_scene: bpy.types.Scene, tiles: EffectTiles) -> Iterator[PreviewSampler]:
    """Samples through the same preview scene the catalog's tiles render in."""
    with preview_sampler(identity, camera_scene, preview=tiles.preview) as active:
        yield active
