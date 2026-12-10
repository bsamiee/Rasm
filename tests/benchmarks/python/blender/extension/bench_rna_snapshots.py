"""Benchmarks for RNA snapshot projection/restoration and native property access."""

from collections.abc import Callable, Mapping
from typing import Annotated, Literal

import bpy
from expression import Some
import pytest

from rasm.blender_host.bench.scenes import build_instanced_field, digest_scene_geometry
from rasm.blender_host.plugin import datablock_counts, Registered
from rasm.testing import settled
from rasm.testing.bench import BenchmarkFixture
from rasm_extension.data import assigned, Descriptor, RnaPath, Snapshot, Value
from rasm_extension.settings import Attachment

# --- [TYPES] ----------------------------------------------------------------------------

type _BenchRowCollection = bpy.types.bpy_prop_collection_idprop[_BenchRow]

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

# --- [MODELS] ---------------------------------------------------------------------------


class _BenchRow(bpy.types.PropertyGroup):
    """One nested RNA row."""

    label: Annotated[str, bpy.props.StringProperty(default="")]
    weight: Annotated[float, bpy.props.FloatProperty(default=1.0)]


class _BenchSettings(bpy.types.PropertyGroup):
    """Scene settings with nested RNA collections."""

    gain: Annotated[float, bpy.props.FloatProperty(default=1.0)]
    active_layer: Annotated[str, bpy.props.StringProperty(default="Beauty")]
    rows: Annotated[_BenchRowCollection, bpy.props.CollectionProperty(type=_BenchRow)]


class _AccessSettings(bpy.types.PropertyGroup):
    """Equivalent transformed and custom integer properties backed by native RNA storage."""

    def custom_get(self) -> int:
        storage = self.bl_system_properties_get(do_create=True)
        assert storage is not None
        return int(storage.get("custom", 0))

    def custom_set(self, value: int) -> None:
        storage = self.bl_system_properties_get(do_create=True)
        assert storage is not None
        storage["custom"] = value

    custom: Annotated[int, bpy.props.IntProperty(get=custom_get, set=custom_set)]
    transformed: Annotated[int, bpy.props.IntProperty(get_transform=lambda _self, value, is_set: value - 1 if is_set else value, set_transform=lambda _self, value, _current, _is_set: value + 1)]


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("object_count,row_count", [pytest.param(50, 8, id="easy-50-objs-8-rows"), pytest.param(2000, 128, id="hard-2000-objs-128-rows")])
def test_bench_rna_snapshot_capture_parse_and_restore(benchmark: BenchmarkFixture, registered: Registered, scene: bpy.types.Scene, object_count: int, row_count: int) -> None:
    """Measures capture, serialization, projection and restoration over all animated objects and nested RNA rows."""
    objects = build_instanced_field(scene, object_count=object_count, mesh_cuts=1)
    attachment = Attachment(key="bench_rna", form=_BenchSettings, owner=bpy.types.Scene)
    active = registered((attachment,))
    settings = settled(attachment.read(active, scene))
    settings.gain = 2.5
    settings.active_layer = "Combined"
    for index in range(row_count):
        item = settings.rows.add()
        item.label = f"row-{index:04d}"
        item.weight = float(index) * 0.25

    for obj in objects:
        location = obj.location.copy()
        assert obj.keyframe_insert(data_path="location", frame=1)
        obj.location.z += 1.0
        assert obj.keyframe_insert(data_path="location", frame=24)
        obj.location = location
    selection = Some(tuple(settled(Descriptor.resolve(objects[0], (member,), bpy.types.Property)) for member in ("location", "rotation_euler", "scale")))

    def capture() -> tuple[Snapshot, ...]:
        return (settled(Snapshot.capture(settings, owned=active.owns)), *(settled(Snapshot.capture(obj, selection)) for obj in objects))

    expected = tuple(snapshot.text for snapshot in capture())
    expected_z = tuple(obj.location.z for obj in objects)
    expected_geometry = digest_scene_geometry(scene)
    before_ids = datablock_counts()
    mutations: tuple[Mapping[RnaPath, Value], ...] = tuple({("location",): (float(index), 0.5, 10.0)} for index in range(object_count))

    def run() -> tuple[Snapshot, ...]:
        captured = tuple(settled(Snapshot.parsed("rna", snapshot.text)) for snapshot in capture())
        settings.gain = 9.0
        settings.rows.clear()
        for obj, values in zip(objects, mutations, strict=True):
            settled(assigned(obj, values))
        current = capture()
        for owner, wanted, present in zip((settings, *objects), captured, current, strict=True):
            sparse, _ = settled(wanted.projected(owner, present))
            settled(sparse.apply(owner).outcome)
        return captured

    actual = benchmark.pedantic(run, rounds=3, warmup_rounds=1, iterations=1)
    assert tuple(snapshot.text for snapshot in actual) == expected
    assert tuple(snapshot.text for snapshot in capture()) == expected
    assert digest_scene_geometry(scene) == expected_geometry
    scene.frame_set(24)
    assert tuple(obj.location.z for obj in objects) == pytest.approx(tuple(z + 1.0 for z in expected_z))
    scene.frame_set(1)
    assert digest_scene_geometry(scene) == expected_geometry
    assert datablock_counts() == before_ids
    benchmark.extra_info.update(digest=expected_geometry, snapshots=len(actual), undo_bytes=bpy.app.memory_usage_undo())


@pytest.mark.parametrize("iterations", [pytest.param(1000, id="easy-1k"), pytest.param(100_000, id="hard-100k")])
@pytest.mark.parametrize("method", ["transform", "custom", "idprops"])
def test_bench_rna_property_access(benchmark: BenchmarkFixture, registered: Registered, scene: bpy.types.Scene, iterations: int, method: Literal["transform", "custom", "idprops"]) -> None:
    """Compares get/set transforms, custom getters/setters and direct IDProperty increments."""
    attachment = Attachment(key="bench_access", form=_AccessSettings, owner=bpy.types.Scene)
    active = registered((attachment,))
    settings = settled(attachment.read(active, scene))

    def transform() -> int:
        for _ in range(iterations):
            settings.transformed += 1
        return settings.transformed

    def custom() -> int:
        for _ in range(iterations):
            settings.custom += 1
        return settings.custom

    def idprops() -> int:
        for _ in range(iterations):
            scene["bench_access_value"] = int(scene["bench_access_value"]) + 1
        return int(scene["bench_access_value"])

    def setup() -> None:
        settings.transformed = 0
        settings.custom = 0
        scene["bench_access_value"] = 0

    targets: dict[str, Callable[[], int]] = {"transform": transform, "custom": custom, "idprops": idprops}
    before_ids = datablock_counts()
    result = benchmark.pedantic(targets[method], setup=setup, rounds=5, warmup_rounds=1, iterations=1)
    assert result == iterations
    assert datablock_counts() == before_ids
