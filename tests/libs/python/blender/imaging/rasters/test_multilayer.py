"""OpenEXR data and display windows, planes and metadata."""

from contextlib import closing
import itertools
import pathlib

from expression import Ok
import numpy
from numpy.typing import NDArray
import OpenEXR
import OpenImageIO
import pytest

from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.formats import Deflate, Dwa, Storage
from rasm.rasters.files.multilayer import Multilayer, Pass, PassRole
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module", params=(pytest.param(False, id="multipart"), pytest.param(True, id="interleaved")))
def beauty_depth_parts(request: pytest.FixtureRequest) -> tuple[tuple[Pass, ...], ...]:
    """Supplies the same immutable pass layout in separate and interleaved parts."""
    beauty = Pass(layer="Beauty", channels=("R", "G", "B"), role=PassRole.COLOR)
    depth = Pass(layer="Depth", channels=("Z",), role=PassRole.DATA)
    return ((beauty, depth),) if request.param else ((beauty,), (depth,))


# --- [TESTS] ----------------------------------------------------------------------------


def test_multilayer_keeps_data_lossless_in_mixed_and_separate_parts(tmp_path: pathlib.Path, beauty_depth_parts: tuple[tuple[Pass, ...], ...]) -> None:
    """Protect data channels regardless of how image parts are grouped."""
    beauty, depth = itertools.chain.from_iterable(beauty_depth_parts)
    beauty_pixels = numpy.full((6, 8, 3), (0.5, 0.25, 0.125), dtype=numpy.float32)
    depth_pixels = numpy.linspace(1.0, 48.1, 48, dtype=numpy.float32).reshape(6, 8, 1)
    planes = {beauty: beauty_pixels, depth: depth_pixels}

    path = tmp_path / "multi.exr"
    storage = Storage(depth=Depth.HALF, compression=Dwa())
    settled(Multilayer.written(path, beauty_depth_parts, storage, (8, 6), {"volatile": "v1", "stable": "keep"}, lambda p: Ok(planes[p])))

    multi = settled(Multilayer.read(path))
    assert {layer.name for layer in multi.layers} == {"Beauty", "Depth"}
    assert multi.metadata(0).get("stable") == "keep"
    expected = ("dwaa", "zip") if len(beauty_depth_parts) == 2 else ("zip",)
    with closing(OpenImageIO.ImageInput.open(str(path))) as native:
        for index, codec in enumerate(expected):
            assert native.seek_subimage(index, 0), native.geterror()
            assert native.spec().get_string_attribute("compression").startswith(codec)
        assert not native.seek_subimage(len(expected), 0)

    numpy.testing.assert_array_equal(settled(multi.picked(("Missing", "Depth"), ("Z",))), depth_pixels)
    numpy.testing.assert_allclose(settled(multi.picked(("Beauty",), ("B", "R"))), beauty_pixels[..., (2, 0)], atol=1e-3)
    refused(multi.deep_samples(), Reason.OUTSIDE)

    assert len(refused(multi.picked(("NoA", "NoB"), ("R",)), Reason.ABSENT)) == 1

    mtime_before = path.stat().st_mtime_ns
    settled(Multilayer.rewritten(path, None, lambda names: names))
    assert path.stat().st_mtime_ns == mtime_before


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
    file = settled(Multilayer.read(path))
    shown = settled(file.planes((layer.picked(("R", "A")) for layer in file.layers), window=file.display))
    for plane, expected in zip(shown, (chair * 0, chair, chair * 0), strict=True):
        numpy.testing.assert_array_equal(plane, expected)


@pytest.mark.parametrize("identified", [True, False], ids=("ids-beside-colors", "colors-alone"))
@pytest.mark.parametrize("compression", [None, OpenEXR.ZIPS_COMPRESSION], ids=("preserve", "recompress"))
def test_exr_rewrite_moves_the_windows_and_preserves_mixed_channel_samples(tmp_path: pathlib.Path, compression: OpenEXR.Compression | None, *, identified: bool) -> None:
    """Translate EXR windows without converting sample types, so each pixel reads back at its place in the display window and nothing around it."""
    path = tmp_path / "overscan.exr"
    planes = {
        **({"Object.ID": numpy.array([[0, 1, 2**24 + 1, 2**32 - 1], [2**31 + 5, 7, 9, 11]], dtype=numpy.uint32)} if identified else {}),
        "Depth.V": numpy.array([[-2.0, 0.5, 1.0, 1000.0], [0.625, 0.75, 0.0, -0.375]], dtype=numpy.float32),
        "Beauty.R": numpy.array([[0.5, 0.25, 0.125, 0.0], [0.0, 0.125, 0.25, 0.5]], dtype=numpy.float16),
    }
    header = {"dataWindow": ((-3, 4), (0, 5)), "displayWindow": ((-2, 3), (2, 6)), "compression": OpenEXR.NO_COMPRESSION}
    normal = numpy.array([[1.0, -0.5], [0.25, -0.75]], dtype=numpy.float32)
    second = {**header, "dataWindow": ((-2, 4), (-1, 5)), "compression": OpenEXR.RLE_COMPRESSION}
    OpenEXR.File([OpenEXR.Part(header, planes.copy(), "Mixed"), OpenEXR.Part(second, {"Normals.Y": normal}, "Normals")]).write(str(path))

    settled(Multilayer.rewritten(path, OpenImageIO.ROI(-2, 3, 4, 6), lambda names: tuple(name.replace("Depth.V", "Depth.Z") for name in names), compression=compression))
    expected = (
        ("Mixed", OpenEXR.NO_COMPRESSION, ((-1, 0), (2, 1)), {name.replace("Depth.V", "Depth.Z"): values for name, values in planes.items()}),
        ("Normals", OpenEXR.RLE_COMPRESSION, ((0, 0), (1, 1)), {"Normals.Y": normal}),
    )
    with OpenEXR.File(str(path), separate_channels=True) as delivered:
        for part, (name, codec, window, channels) in zip(delivered.parts, expected, strict=True):
            assert (part.name(), part.compression()) == (name, codec if compression is None else compression)
            numpy.testing.assert_array_equal(part.header["dataWindow"], window)
            numpy.testing.assert_array_equal(part.header["displayWindow"], ((0, 0), (4, 1)))
            assert part.channels.keys() == channels.keys()
            for channel, values in channels.items():
                numpy.testing.assert_array_equal(part.channels[channel].pixels, values, strict=True)

    file = settled(Multilayer.read(path))
    (shown,) = settled(file.planes((((0, "Depth.Z"), (1, "Normals.Y")),), window=file.display))
    numpy.testing.assert_array_equal(shown[..., 0], [[0.5, 1.0, 1000.0, 0.0, 0.0], [0.75, 0.0, -0.375, 0.0, 0.0]])
    numpy.testing.assert_array_equal(shown[..., 1], [[1.0, -0.5, 0.0, 0.0, 0.0], [0.25, -0.75, 0.0, 0.0, 0.0]])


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
    assert tuple(samples.samples(pixel) for pixel in range(6)) == (0, 2, 0, 1, 0, 0)
    assert tuple(samples.deep_value_uint(pixel, identifier, sample) for pixel, sample in ((1, 0), (1, 1), (3, 0))) == (2**31 + 1, 2**31 + 3, 2**32 - 1)
    assert tuple(samples.deep_value(pixel, depth, sample) for pixel, sample in ((1, 0), (1, 1), (3, 0))) == (1.25, 3.5, 0.375)
    refused(image.deep_samples(miplevel=1), Reason.ABSENT)


def test_multilayer_fingerprint_filters_metadata_without_excluding_pixels(tmp_path: pathlib.Path, beauty_depth_parts: tuple[tuple[Pass, ...], ...]) -> None:
    """Excluded metadata is ignored, but included metadata and pixels affect the fingerprint."""
    beauty, depth = itertools.chain.from_iterable(beauty_depth_parts)
    storage = Storage(depth=Depth.FLOAT, compression=Deflate())
    plane = numpy.full((2, 3, 3), 0.5, dtype=numpy.float32)
    distances = numpy.ones((2, 3, 1), dtype=numpy.float32)

    def written(name: str, volatile: str, stable: str, pixels: NDArray[numpy.float32]) -> Multilayer:
        path = tmp_path / f"{name}.exr"
        planes = {beauty: pixels, depth: distances}
        settled(Multilayer.written(path, beauty_depth_parts, storage, (3, 2), {"volatile": volatile, "stable": stable}, lambda item: Ok(planes[item])))
        return settled(Multilayer.read(path))

    original = written("original", "v1", "s1", plane)
    changed_volatile = written("volatile", "v2", "s1", plane)
    changed_stable = written("stable", "v1", "s2", plane)
    changed_pixels = written("pixels", "v1", "s1", plane * 2)
    fingerprint = settled(original.fingerprint(include=lambda name: name == "stable"))

    assert fingerprint == settled(changed_volatile.fingerprint(include=lambda name: name == "stable"))
    assert fingerprint != settled(changed_stable.fingerprint(include=lambda name: name == "stable"))
    assert fingerprint != settled(changed_pixels.fingerprint(include=lambda name: name == "stable"))
    assert settled(original.fingerprint(include=lambda name: name == "volatile")) != settled(changed_volatile.fingerprint(include=lambda name: name == "volatile"))
    assert original.parts[0].get_string_attribute("volatile") == "v1"
