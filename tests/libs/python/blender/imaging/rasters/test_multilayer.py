"""OpenEXR files with passes in parts and channels, their windows, deep samples and identity."""

from itertools import starmap
import pathlib
from typing import Final

from expression import Ok, Some
import numpy
from numpy.typing import NDArray
import OpenEXR
import OpenImageIO
import pytest

from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.formats import Dwa, Storage
from rasm.rasters.files.multilayer import Multilayer, Pass, PassRole
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

BEAUTY: Final = Pass(layer="Beauty", channels=("R", "G", "B"), role=PassRole.COLOR)
DEPTH: Final = Pass(layer="Depth", channels=("Z",), role=PassRole.DATA)

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("parts, codecs", [(((BEAUTY,), (DEPTH,)), ("dwaa", "zip")), (((BEAUTY, DEPTH),), ("zip",))], ids=("multipart", "interleaved"))
def test_data_stays_exact_beside_color_stored_with_loss(tmp_path: pathlib.Path, parts: tuple[tuple[Pass, ...], ...], codecs: tuple[str, ...]) -> None:
    """DWA quantizes every channel of a part, so a part that holds data takes a lossless codec and full floats."""
    beauty = numpy.full((6, 8, 3), (0.5, 0.25, 0.125), dtype=numpy.float32)
    depth = numpy.linspace(1.0, 48.1, 48, dtype=numpy.float32).reshape(6, 8, 1)
    path = tmp_path / "multi.exr"
    settled(Multilayer.written(path, parts, Storage(depth=Depth.HALF, compression=Some(Dwa())), (8, 6), {}, lambda item: Ok({BEAUTY: beauty, DEPTH: depth}[item])))
    file = settled(Multilayer.read(path))
    assert tuple(spec.get_string_attribute("compression").partition(":")[0] for spec in file.parts.values()) == codecs
    numpy.testing.assert_array_equal(settled(file.picked(("Missing", "Depth"), ("Z",))), depth)
    numpy.testing.assert_allclose(settled(file.picked(("Beauty",), ("B", "R"))), beauty[..., (2, 0)], atol=1e-3)
    refused(file.picked(("NoA", "NoB"), ("R",)), Reason.ABSENT)


def test_empty_passes_keep_their_layers_in_one_pixel_behind_a_first_part_of_full_size(tmp_path: pathlib.Path) -> None:
    """A sequence keeps every layer on each frame, and Blender reads each part at the size of the first."""
    passes = tuple(Pass(layer=name, channels=("R", "A"), role=PassRole.COLOR, empty=name != "Chair") for name in ("Lamp", "Chair", "Table"))
    chair = numpy.arange(96, dtype=numpy.float32).reshape(6, 8, 2)
    path = tmp_path / "ids.exr"
    settled(Multilayer.written(path, tuple((item,) for item in passes), Storage(depth=Depth.HALF), (8, 6), {}, {passes[1]: Ok(chair)}.__getitem__))

    with OpenEXR.File(str(path), separate_channels=True) as delivered:
        assert tuple(part.name() for part in delivered.parts) == ("Lamp", "Chair", "Table")
        for part, corner in zip(delivered.parts, ((7, 5), (7, 5), (0, 0)), strict=True):
            numpy.testing.assert_array_equal(part.header["dataWindow"], ((0, 0), corner))
            numpy.testing.assert_array_equal(part.header["displayWindow"], ((0, 0), (7, 5)))
    shown = settled(settled(Multilayer.read(path)).display_planes(tuple((index, f"{item.layer}.{channel}") for channel in item.channels) for index, item in enumerate(passes)))
    for plane, expected in zip(shown, (chair * 0, chair, chair * 0), strict=True):
        numpy.testing.assert_array_equal(plane, expected)


@pytest.mark.parametrize("compression", [None, OpenEXR.ZIPS_COMPRESSION], ids=("preserve", "recompress"))
def test_exr_rewrite_moves_the_windows_and_preserves_mixed_channel_samples(tmp_path: pathlib.Path, compression: OpenEXR.Compression | None) -> None:
    """A crop puts the display origin at zero and shifts the data of every part with it, each channel in its own type and name."""
    path = tmp_path / "overscan.exr"
    planes = {
        "Object.ID": numpy.array([[0, 1, 2**24 + 1, 2**32 - 1], [2**31 + 5, 7, 9, 11]], dtype=numpy.uint32),
        "Depth.V": numpy.array([[-2.0, 0.5, 1.0, 1000.0], [0.625, 0.75, 0.0, -0.375]], dtype=numpy.float32),
        "Beauty.R": numpy.array([[0.5, 0.25, 0.125, 0.0], [0.0, 0.125, 0.25, 0.5]], dtype=numpy.float16),
    }
    normal = numpy.array([[1.0, -0.5], [0.25, -0.75]], dtype=numpy.float32)
    display = ((-2, 3), (2, 6))
    first = {"dataWindow": ((-3, 4), (0, 5)), "displayWindow": display, "compression": OpenEXR.NO_COMPRESSION}
    second = {"dataWindow": ((-2, 4), (-1, 5)), "displayWindow": display, "compression": OpenEXR.RLE_COMPRESSION}
    OpenEXR.File([OpenEXR.Part(first, planes.copy(), "Mixed"), OpenEXR.Part(second, {"Normals.Y": normal}, "Normals")]).write(str(path))

    settled(Multilayer.rewritten(path, Some(OpenImageIO.ROI(-2, 3, 4, 6)), lambda names: tuple(name.replace("Depth.V", "Depth.Z") for name in names), compression=compression))
    expected = (
        ("Mixed", OpenEXR.NO_COMPRESSION, ((-1, 0), (2, 1)), {"Object.ID": planes["Object.ID"], "Depth.Z": planes["Depth.V"], "Beauty.R": planes["Beauty.R"]}),
        ("Normals", OpenEXR.RLE_COMPRESSION, ((0, 0), (1, 1)), {"Normals.Y": normal}),
    )
    with OpenEXR.File(str(path), separate_channels=True) as delivered:
        for part, (name, codec, window, channels) in zip(delivered.parts, expected, strict=True):
            assert (part.name(), part.compression()) == (name, codec if compression is None else compression)
            numpy.testing.assert_array_equal(part.header["dataWindow"], window)
            numpy.testing.assert_array_equal(part.header["displayWindow"], ((0, 0), (4, 1)))
            assert part.channels.keys() == channels.keys()
            for channel, samples in channels.items():
                numpy.testing.assert_array_equal(part.channels[channel].pixels, samples, strict=True)


def test_deep_exr_preserves_empty_pixels_sample_order_and_native_ids(tmp_path: pathlib.Path) -> None:
    """Read deep samples and their integer identifiers in the original order."""
    path = tmp_path / "deep.exr"
    ids = numpy.full((2, 3), None, dtype=object)
    depths = numpy.full_like(ids, None)
    ids[0, 1] = numpy.array((2**31 + 1, 2**31 + 3), dtype=numpy.uint32)
    depths[0, 1] = numpy.array((1.25, 3.5), dtype=numpy.float32)
    ids[1, 0] = numpy.array((2**32 - 1,), dtype=numpy.uint32)
    depths[1, 0] = numpy.array((0.375,), dtype=numpy.float32)
    OpenEXR.File({"type": OpenEXR.deepscanline, "compression": OpenEXR.ZIPS_COMPRESSION}, {"id": ids, "Z": depths}).write(str(path))

    image = settled(Multilayer.read(path))
    samples = settled(image.deep_samples())
    identifier, depth = (image.parts[0].channelindex(name) for name in ("id", "Z"))
    found = [[(samples.deep_value_uint(pixel, identifier, index), samples.deep_value(pixel, depth, index)) for index in range(samples.samples(pixel))] for pixel in range(6)]
    assert found == [[], [(2**31 + 1, 1.25), (2**31 + 3, 3.5)], [], [(2**32 - 1, 0.375)], [], []]


def test_a_fingerprint_follows_pixels_and_the_metadata_it_includes(tmp_path: pathlib.Path) -> None:
    """Two renders of one picture differ in their dates alone, and compare as equal once those are left out."""

    def written(name: str, date: str, scene: str, level: float) -> Multilayer:
        path = tmp_path / f"{name}.exr"
        planes: dict[Pass, NDArray[numpy.float32]] = {BEAUTY: numpy.full((2, 3, 3), level, numpy.float32), DEPTH: numpy.ones((2, 3, 1), numpy.float32)}
        settled(Multilayer.written(path, ((BEAUTY, DEPTH),), Storage(), (3, 2), {"date": date, "scene": scene}, lambda item: Ok(planes[item])))
        return settled(Multilayer.read(path))

    first, later, renamed, brighter = starmap(written, (("first", "1", "a", 0.5), ("later", "2", "a", 0.5), ("renamed", "1", "b", 0.5), ("brighter", "1", "a", 1.0)))
    kept, *changed = (settled(file.fingerprint(include=lambda name: name == "scene")) for file in (first, renamed, brighter))
    assert settled(later.fingerprint(include=lambda name: name == "scene")) == kept
    assert kept not in changed
    assert settled(first.fingerprint(include=lambda name: name == "date")) != settled(later.fingerprint(include=lambda name: name == "date"))
