"""Shared fixtures for in-Blender `rasm_extension` tests."""

from collections.abc import Callable, Iterator, Mapping
import inspect
from pathlib import Path
from types import ModuleType

import bpy
import numpy as np
import numpy.typing as npt
import pytest

from rasm_extension.commands.operators import called
from rasm_extension.data import Identity, Registration
from rasm_extension.render import CompositorEffect, CompositorRecord, Entry, Mix, PreviewScene
from rasm_records import Outcome
from rasm_testing import settled

# --- [TYPES] ----------------------------------------------------------------------------

type EffectEvaluator = Callable[[CompositorRecord, npt.NDArray[np.float32], Mix], npt.NDArray[np.float32]]
type OpCaller = Callable[[Identity, str, Mapping[str, object]], Outcome[frozenset[str]]]

# --- [HOOKS] ----------------------------------------------------------------------------


def pytest_pycollect_makeitem(collector: pytest.Module | pytest.Class, name: str, obj: object) -> list[pytest.Function] | None:
    """Collects `@pytest.mark.blender_ui` generator tests so `bootstrap.py` can step them through Blender's timer loop."""
    return [pytest.Function.from_parent(collector, name=name, callobj=obj)] if name.startswith("test_") and inspect.isgeneratorfunction(obj) else None


# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.fixture
def scene() -> bpy.types.Scene:
    """Returns the non-None active scene of the freshly reset Blender file."""
    active = bpy.context.scene
    assert active is not None
    return active


@pytest.fixture
def render_output_dir(tmp_path: Path) -> Iterator[Path]:
    """Points `preferences.filepaths.render_output_directory` at a fresh temp directory and restores it on teardown."""
    out_dir = tmp_path / "renders"
    out_dir.mkdir()
    preferences = bpy.context.preferences
    assert preferences is not None
    prior = preferences.filepaths.render_output_directory
    preferences.filepaths.render_output_directory = str(out_dir)
    try:
        yield out_dir
    finally:
        preferences.filepaths.render_output_directory = prior


@pytest.fixture
def call_op() -> OpCaller:
    """Invokes a registered extension operator by `(identity, key, params)` through `called`."""

    def invoke(active: Identity, key: str, params: Mapping[str, object] = {}) -> Outcome[frozenset[str]]:
        operator = getattr(getattr(bpy.ops, active.manifest.id), key)
        return called(operator, params)

    return invoke


@pytest.fixture
def eval_effect(addon: ModuleType, scene: bpy.types.Scene) -> EffectEvaluator:
    """Evaluates a single `CompositorRecord` through `PreviewScene.sampled` and releases any runtime preview scenes on teardown."""
    preview = PreviewScene()

    def run(record: CompositorRecord, pixels: npt.NDArray[np.float32], mix: Mix = Mix.REPLACE) -> npt.NDArray[np.float32]:
        effect = CompositorEffect(record=type(record), mix=mix)
        with Registration(addon.__name__, (preview, effect)).opened() as entered:
            active = settled(entered)
            try:
                entry = settled(effect.appended(active, scene, Entry(record=record)))
                return settled(preview.sampled(active, scene, (entry,), np.ascontiguousarray(pixels, dtype=np.float32)))
            finally:
                held = tuple(block for block, _ in preview.scene.held(active))
                if held:
                    bpy.data.batch_remove(ids=held)

    return run
