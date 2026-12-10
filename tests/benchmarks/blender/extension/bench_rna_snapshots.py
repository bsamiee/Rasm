"""Benchmarks for `rasm_extension.data` RNA snapshots (`Snapshot.capture`, `parsed`, `projected`, `apply`, and `assigned`)."""

from typing import Annotated

import bpy
import pytest
from rasm_bench_blender_support import assert_zero_datablock_leak, BenchmarkFixture, build_instanced_field, digest_scene_geometry, snapshot_datablocks
from rasm_blender_testing.plugin import Registered

from rasm_extension.data import assigned, Snapshot
from rasm_extension.settings import Attachment
from rasm_testing import settled

# --- [MODELS] ---------------------------------------------------------------------------


class _BenchRow(bpy.types.PropertyGroup):
    """Benchmark RNA collection row."""

    label: Annotated[str, bpy.props.StringProperty(default="")]
    weight: Annotated[float, bpy.props.FloatProperty(default=1.0)]


type _BenchRowCollection = bpy.types.bpy_prop_collection_idprop[_BenchRow]


class _BenchSettings(bpy.types.PropertyGroup):
    """Benchmark scene PropertyGroup exercising nested collections and scalar RNA descriptors."""

    gain: Annotated[float, bpy.props.FloatProperty(default=1.0)]
    active_layer: Annotated[str, bpy.props.StringProperty(default="Beauty")]
    rows: Annotated[_BenchRowCollection, bpy.props.CollectionProperty(type=_BenchRow)]


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("object_count,row_count", [pytest.param(50, 8, id="easy-50-objs-8-rows"), pytest.param(1000, 128, id="hard-1000-objs-128-rows")])
def test_bench_rna_snapshot_capture_parse_and_restore(benchmark: BenchmarkFixture, registered: Registered, scene: bpy.types.Scene, object_count: int, row_count: int) -> None:
    """Measures `Snapshot.capture`, `Snapshot.parsed`, `projected`, and `apply` across Easy and Hard RNA trees."""
    objects = build_instanced_field(scene, object_count=object_count, mesh_cuts=1)
    attachment = Attachment(key="bench_rna", form=_BenchSettings, owner=bpy.types.Scene)
    active = registered((attachment,))
    settings = getattr(scene, active.identifier(attachment.key))
    settings.gain = 2.5
    settings.active_layer = "Combined"
    for index in range(row_count):
        item = settings.rows.add()
        item.label = f"row-{index:04d}"
        item.weight = float(index) * 0.25

    before_ids = snapshot_datablocks()
    sample_objects = objects[: min(64, object_count)]

    def run() -> tuple[int, int]:
        captured = settled(Snapshot.capture(scene, owned=active.owns))
        reparsed = settled(Snapshot.parsed("scene", captured.text))
        applied_count = 0
        for index, obj in enumerate(sample_objects):
            settled(assigned(obj, {("location",): (float(index), 0.5, 1.0)}))
            applied_count += 1
        settled(reparsed.apply(scene).outcome)
        return len(captured.text), applied_count

    text_len, applied_count = benchmark(run)
    assert text_len > 0
    assert applied_count == len(sample_objects)
    assert len(digest_scene_geometry(scene)) == 16
    assert_zero_datablock_leak(before_ids, snapshot_datablocks(), label=f"rna-snapshots-{object_count}")
