"""Metrics of view layers that rendered to their end, in the messages Blender 5.4 logs."""

from rasm.blender_host.cycles_log import CyclesMetrics

# --- [TESTS] ----------------------------------------------------------------------------


def test_view_layer_takes_the_sample_time_of_its_last_view_and_its_highest_memory() -> None:
    """Each view logs a report of its own, and adaptive sampling leaves out the average."""
    log = """\
Info: a line another program part printed
00:00.810  render           | Start rendering: Scene, Main
00:00.900  render           | Fra: 1 | Mem: 160M | Waiting for render to start
00:00.950  render           | Fra: 1 | Remaining: 00:01.2 | Mem: 512M | Rendering | Sample 8/32
00:01.000  cycles           | Full path tracing report:
                            | Render Scheduler Summary
                            |
                            |           Path Tracing             0.125000             0.062500
                            | Average time per sample: 0.075000 seconds
00:01.100  render           | Fra: 1 | Mem: 160M | Finished
00:01.100  cycles           | Full path tracing report:
                            | Render Scheduler Summary
                            |           Path Tracing             0.375000             0.031250
00:01.200  cycles           | Total render time: 0.75
00:01.200  cycles           | Render time (without synchronization): 0.625
00:01.800  render           | Start rendering: Scene, Foreground
00:02.000  cycles           | Render time (without synchronization): 0.25
"""
    assert tuple(CyclesMetrics.read(log)) == (CyclesMetrics(render_ns=625_000_000, render_sample_ns=31_250_000, render_peak_bytes=536_870_912), CyclesMetrics(render_ns=250_000_000))


def test_view_layers_that_were_cancelled_or_failed_give_no_metrics() -> None:
    """A cancelled layer can log its render time or stop before it."""
    log = """\
00:00.110  render           | Start rendering: Scene, Stopped
00:00.150  cycles           | Rendering was canceled.
00:00.200  render           | Start rendering: Scene, Kept
00:00.450  cycles           | Render time (without synchronization): 0.25
00:00.510  render           | Start rendering: Scene, Cancelled
00:00.550  cycles           | Rendering was canceled.
00:00.590  cycles           | Render time (without synchronization): 0.075
00:00.910  render           | Start rendering: Scene, Failed
00:00.920  render           | Fra: 3 | Mem: 160M | Waiting for render to start
00:00.940  render           | Fra: 3 | Mem: 192M | Out of memory
00:00.950  cycles           | Render time (without synchronization): 0.03
00:01.000  render           | Start rendering: Scene, Unfinished
"""
    assert tuple(CyclesMetrics.read(log)) == (CyclesMetrics(render_ns=250_000_000),)
