"""Shared Darkroom extension fixtures and headless `PreviewScene` compositor sampler for `rasm-bench-blender-darkroom`."""

from collections.abc import Callable, Iterator, Mapping
from importlib import import_module
from types import ModuleType, SimpleNamespace

import bpy
import numpy as np
import numpy.typing as npt
import pytest
from rasm_testing import settled

# --- [TYPES] ----------------------------------------------------------------------------

type CompositorSampler = Callable[[tuple[bpy.types.SceneCompositorEffect, ...], npt.NDArray[np.float32]], npt.NDArray[np.float32]]

# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="session")
def darkroom(addon: ModuleType) -> SimpleNamespace:
    """Returns the installed Darkroom package, vendored Rasm submodules, and effect placement helpers."""
    load = lambda name: import_module(f"{addon.__name__}.{name}")
    dispatchers = load("rasm_extension.data._lifecycle.registration").DISPATCHERS
    identity = next(held for held in dispatchers._values if held.package == addon.__name__)  # ruff: ignore[private-member-access]
    render = load("rasm_extension.render")
    catalog = load("catalog")

    def place(scene: bpy.types.Scene, effect: object, record: object | None = None, *, values: Mapping[object, object] | None = None) -> bpy.types.SceneCompositorEffect:
        chosen = settled(effect.seeded(scene)) if record is None else record
        entry = settled(catalog.chain.placed(identity, scene, effect, render.Entry(record=chosen)))
        if values:
            settled(render.entered(identity, entry, values))
        return entry

    return SimpleNamespace(
        addon=addon,
        identity=identity,
        data=load("rasm_extension.data"),
        nodes=load("rasm_extension.nodes"),
        render=render,
        records=load("rasm_records"),
        rendering=load("rasm_rendering"),
        catalog=catalog,
        renders=load("render.renders"),
        temporal=load("render.temporal"),
        ui=load("rasm_extension.ui"),
        module=load,
        place=place,
    )


@pytest.fixture
def scene() -> bpy.types.Scene:
    """Returns the active factory-empty Blender scene with perspective camera and compositing enabled."""
    active = bpy.context.scene
    assert active is not None
    if active.camera is None:
        camera_data = bpy.data.cameras.new("BenchCamera")
        camera = bpy.data.objects.new("BenchCamera", camera_data)
        active.collection.objects.link(camera)
        active.camera = camera
    active.render.use_compositing = True
    return active


@pytest.fixture
def sampler(darkroom: SimpleNamespace, scene: bpy.types.Scene) -> Iterator[CompositorSampler]:
    """Yields a headless compositor sampler over `PreviewScene` and removes its runtime scene on teardown."""
    preview = darkroom.render.PreviewScene()

    def run(entries: tuple[bpy.types.SceneCompositorEffect, ...], plane: npt.NDArray[np.float32], /) -> npt.NDArray[np.float32]:
        return settled(preview.sampled(darkroom.identity, scene, entries, np.ascontiguousarray(plane, dtype=np.float32)))

    try:
        yield run
    finally:
        held = tuple(block for block, _ in preview.scene.held(darkroom.identity))
        if held:
            bpy.data.batch_remove(ids=held)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CompositorSampler", "darkroom", "sampler", "scene"]
