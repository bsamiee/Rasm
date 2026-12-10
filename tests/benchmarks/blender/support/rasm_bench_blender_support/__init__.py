"""Procedural Blender benchmark scenes, Cycles log metrics, device selection, and anti-DCE oracles."""

from rasm_bench_blender_support.cycles_log import CyclesMetrics, parse_cycles_log
from rasm_bench_blender_support.devices import available_backends, ComputeBackend, configure_cycles_device
from rasm_bench_blender_support.harness import BenchmarkFixture, measure_samples, wait_for_shaders, write_extra_metrics
from rasm_bench_blender_support.oracles import assert_non_black, assert_pixel_parity, assert_zero_datablock_leak, digest_array, digest_node_tree, digest_scene_geometry, snapshot_datablocks
from rasm_bench_blender_support.scenes import build_architectural_studio, build_hdr_plate_image, build_instanced_field, build_turntable_scene, StudioScene

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "BenchmarkFixture",
    "ComputeBackend",
    "CyclesMetrics",
    "StudioScene",
    "assert_non_black",
    "assert_pixel_parity",
    "assert_zero_datablock_leak",
    "available_backends",
    "build_architectural_studio",
    "build_hdr_plate_image",
    "build_instanced_field",
    "build_turntable_scene",
    "configure_cycles_device",
    "digest_array",
    "digest_node_tree",
    "digest_scene_geometry",
    "measure_samples",
    "parse_cycles_log",
    "snapshot_datablocks",
    "wait_for_shaders",
    "write_extra_metrics",
]
