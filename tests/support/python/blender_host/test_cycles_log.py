"""Render, sample and device metrics across complete and interrupted Cycles reports."""

from rasm.blender_host.bench.cycles_log import CyclesMetrics, parse_cycles_log

# --- [TESTS] ----------------------------------------------------------------------------


def test_cycles_log_uses_the_final_view_timing_and_ignores_non_device_peaks() -> None:
    """A view layer's footer and sample average describe its final view."""
    log = """\
00:00.800  render           | Rendering frame -1
00:00.810  render           | Start rendering: Scene, Main
00:01.000  cycles           | System memory statistics after full device sync:
                            |   Usage: 16,777,216 (16.00M)
                            |   Peak: 33,554,432 (32.00M)
00:01.000  render           | Fra: -1 | Mem: 160M | Finished
00:01.000  cycles           | Full path tracing report:
                            | Render Scheduler Summary
                            |       Path Tracing             0.125000             0.062500
                            | Average time per sample: 0.075000 seconds
00:01.100  cycles           | Full path tracing report:
                            | Render Scheduler Summary
                            |       Path Tracing             0.375000             0.031250
Image statistics:
    Peak total image memory: 49.00M (51,380,224)
    Tiles:
      Peak: 512 (50.0%)
00:01.200  cycles           | Total render time: 0.75
00:01.200  cycles           | Render time (without synchronization): 0.625
00:01.800  192M  render     | Start rendering: Scene, Foreground
00:02.00 |       Path Tracing             0.160000             0.040000
00:02.00 | Average time per sample: 0.050000 seconds
00:02.00 | Render time (without synchronization): 0.250
"""
    assert parse_cycles_log(log) == (CyclesMetrics(render_ns=625_000_000, render_sample_ns=31_250_000), CyclesMetrics(render_ns=250_000_000, render_sample_ns=50_000_000))


def test_cycles_log_discards_cancelled_and_unfinished_layers() -> None:
    """A cancelled callback can omit its footer or emit a partial render duration."""
    log = """\
00:00.100  render           | Rendering frame 1
00:00.110  render           | Start rendering: Scene, First
00:00.150  cycles           | Rendering was canceled.
00:00.200  render           | Start rendering: Scene, Second
00:00.450  cycles           | Render time (without synchronization): 0.250
00:00.500  render           | Rendering frame 2
00:00.510  render           | Start rendering: Scene, Main
00:00.580  render           | Fra: 2 | Mem: 160M | Cancelled
00:00.590  cycles           | Render time (without synchronization): 0.075
00:00.600  render           | Start rendering: Scene, Unfinished
00:00.610  render           | Fra: 2 | Mem: 160M | Rendering | Sample 8/32
00:00.620  cycles           | Full path tracing report:
                            | Render Scheduler Summary
                            |       Path Tracing             0.125000             0.015000
00:00.700  render           | Rendering frame 3
00:00.710  render           | Start rendering: Scene, Main
00:00.720  render           | Fra: 3 | Mem: 160M | Waiting for render to start
00:00.890  render           | Fra: 3 | Mem: 210M | Finished
00:00.900  cycles           | Render time (without synchronization): 0.125
00:00.910  render           | Start rendering: Scene, Failed
00:00.920  render           | Fra: 3 | Mem: 160M | Waiting for render to start
00:00.940  render           | Fra: 3 | Mem: 192M | Failed to allocate memory
00:00.950  cycles           | Render time (without synchronization): 0.030
00:01.000  render           | Start rendering: Scene, Truncated
00:01.125  cycles           |       Path Tracing             0.999000             0.999000
"""
    assert parse_cycles_log(log) == (CyclesMetrics(render_ns=250_000_000), CyclesMetrics(render_ns=125_000_000))


def test_cycles_log_scopes_legacy_device_peaks_to_their_render() -> None:
    """A legacy progress row reports device memory separately from Blender's host memory."""
    log = (
        "Fra:1 Mem:2481.06M (Peak 2940.32M) | Time:00:00.80 | Remaining:00:01.21 | Mem:12.50M, Peak:13.50M | Scene, main | Rendering\r\n"
        "Fra:1 Mem:2481.06M (Peak 2940.32M) | Time:00:00.81 | Mem:4.00M, Peak:7.00M | Scene, main | Finished\r\n"
        "I1023 10:11:41.508597 13104 blender_session.cpp:468] Render time (without synchronization): 3.125e-1\r\n"
        "Average time per sample: 0.03125 seconds\r\n"
        "Fra:2 Mem:3000.00M (Peak 4000.00M) | Time:00:00.24 | Mem:4.00M, Peak:6.00M | Scene, main | Finished\r\n"
        "I1023 10:11:41.508597 13104 blender_session.cpp:468] Render time (without synchronization): 0.25\r\n"
        "Fra:3 Mem:6000.00M (Peak 7000.00M) | Time:00:00.24 | Mem:90.00M, Peak:96.00M | Scene, main | Initializing"
    )
    assert parse_cycles_log(log) == (CyclesMetrics(render_ns=312_500_000, render_sample_ns=31_250_000, render_peak_bytes=14_155_776), CyclesMetrics(render_ns=250_000_000, render_peak_bytes=6_291_456))


def test_cycles_log_keeps_footer_continuations_and_resets_after_an_invalid_duration() -> None:
    """A malformed footer still closes its report and its timings stay local."""
    log = """\
00:00.812  cycles           | Render time (without synchronization): 3.125e-1
                            | /blender/intern/cycles/blender/session.cpp:475 render

00:00.812  cycles           | Total render time: 0.5 seconds
00:00.812  cycles           | Average time per sample: 0.03125 seconds
00:00.850  cycles           | Full path tracing report:
                            | Render Scheduler Summary
                            |       Path Tracing             0.125000             0.015000
00:00.860  cycles           | Render time (without synchronization): nan
00:00.950  cycles           | Render time (without synchronization): 0.125
"""
    assert parse_cycles_log(log) == (CyclesMetrics(render_ns=312_500_000, render_sample_ns=31_250_000), CyclesMetrics(render_ns=125_000_000))
