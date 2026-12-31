"""Clips as a player presents them, and clips written without loss."""

from collections.abc import Iterable
from fractions import Fraction
from itertools import chain
import pathlib
from typing import Final

import av
from av.filter import Graph
from expression import Ok
import numpy
from numpy.typing import NDArray
import pytest

from rasm.rasters.files.clips import Clip, write_clips
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

TICK: Final = Fraction(1, 25)

# --- [FIXTURES] -------------------------------------------------------------------------


def bar(moment: int, /) -> NDArray[numpy.uint8]:
    """Draws a bright bar 40 columns wide that moves 8 columns a moment."""
    codes = numpy.full((64, 180, 3), 40, numpy.uint8)
    codes[:, 8 * moment : 8 * moment + 40] = 220
    return codes


def encoded(stream: av.VideoStream, pictures: Iterable[NDArray[numpy.uint8]], first_field: str, /) -> list[av.Packet[av.VideoStream]]:
    """Encodes pictures whose field order is `tff`, `bff` or `prog`, in the order the encoder stores them."""
    graph, codec = Graph(), stream.cctx
    source = graph.add_buffer(width=codec.width, height=codec.height, format=codec.pix_fmt, time_base=TICK)
    graph.link_nodes(source, graph.add("setfield", first_field), graph.add("buffersink")).configure()

    def marked(number: int, codes: NDArray[numpy.uint8], /) -> av.VideoFrame:
        frame = av.VideoFrame.from_ndarray(codes, format="rgb24").reformat(format=codec.pix_fmt, interpolation="POINT")
        frame.pts, frame.time_base = number, TICK
        graph.push(frame)
        return graph.vpull()

    return [*chain.from_iterable(stream.encode(marked(number, codes)) for number, codes in enumerate(pictures)), *stream.encode()]


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("first_field, first_row", [("tff", 0), ("bff", 1)])
def test_an_interlaced_clip_presents_each_field_with_square_pixels(tmp_path: pathlib.Path, first_field: str, first_row: int) -> None:
    """Each stored picture holds two moments in alternate rows, and a player shows both, its pixels of 16:15 widened."""

    def woven(number: int, /) -> NDArray[numpy.uint8]:
        codes = bar(2 * number)
        codes[1 - first_row :: 2] = bar(2 * number + 1)[1 - first_row :: 2]
        return codes

    path = tmp_path / "tape.mov"
    with av.open(path, "w") as container:
        stream = container.add_stream("prores_ks", rate=1 / TICK, options={"flags": "+ildct"})
        codec = stream.cctx
        codec.width, codec.height, codec.pix_fmt, codec.sample_aspect_ratio = 180, 64, "yuv422p10le", Fraction(16, 15)
        container.mux(encoded(stream, map(woven, range(6)), first_field))

    clip = settled(Clip.read(path))
    assert (clip.size, clip.rate) == ((192, 64), 2 / TICK)
    numpy.testing.assert_allclose(clip.times, numpy.arange(12) * float(TICK / 2), atol=1e-9)
    centers = settled(clip.frames(range(12), lambda _, codes: Ok(float(numpy.flatnonzero(codes[32, :, 1] > 130).mean() + 0.5))))
    numpy.testing.assert_allclose(centers, (8.0 * numpy.arange(12) + 20.0) * 16 / 15, atol=1.0)


def test_times_ascend_where_a_file_stamps_pictures_in_stored_order(tmp_path: pathlib.Path) -> None:
    """Some writers stamp B-frames in the order they are stored, while a decoder returns pictures in the order they are shown."""
    path = tmp_path / "stamped.mkv"
    with av.open(path, "w") as container:
        stream = container.add_stream("mpeg4", rate=1 / TICK)
        codec = stream.cctx
        codec.width, codec.height, codec.pix_fmt, codec.max_b_frames = 180, 64, "yuv420p", 2
        for number, packet in enumerate(encoded(stream, map(bar, range(12)), "prog")):
            packet.pts, packet.dts, packet.time_base = number, number, TICK
            container.mux(packet)

    clip = settled(Clip.read(path))
    numpy.testing.assert_allclose(clip.times, numpy.arange(12) * float(TICK), atol=1e-3)
    lefts = settled(clip.frames(range(12), lambda _, codes: Ok(int(numpy.flatnonzero(codes[32, :, 1] > 130)[0]))))
    numpy.testing.assert_allclose(lefts, 8 * numpy.arange(12), atol=1)


def test_written_clips_give_back_every_code_at_their_exact_rate(tmp_path: pathlib.Path) -> None:
    """Clips drawn side by side keep every eight-bit code, and a rate broadcast states over 1001."""
    drawn = numpy.random.default_rng(0).integers(0, 256, (4, 2, 90, 128, 3), numpy.uint8)
    paths = settled(write_clips((tmp_path / "day.mkv", tmp_path / "night.mkv"), (128, 90), 30000 / 1001, map(Ok, drawn)))
    for position, path in enumerate(paths):
        clip = settled(Clip.read(path))
        assert clip.rate == 30000 / 1001
        numpy.testing.assert_array_equal(settled(clip.frames(range(4), lambda _, codes: Ok(codes))), drawn[:, position])


def test_a_clip_without_a_picture_is_refused(tmp_path: pathlib.Path) -> None:
    """Nothing is written for it, so its path would name no file."""
    refused(write_clips((tmp_path / "empty.mkv",), (128, 90), 25.0, ()), Reason.ABSENT)
