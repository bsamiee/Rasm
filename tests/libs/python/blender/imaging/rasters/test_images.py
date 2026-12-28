"""Encodings, color tags, channel selection and lossy storage."""

from contextlib import closing
import pathlib

from expression import NOTHING, Ok
import numpy
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.rasters.color.processors import REC709_SCENE
from rasm.rasters.files import formats, images
from rasm.rasters.files.buffers import Coding, Depth
from rasm.rasters.files.formats import Codec, Deflate, Dwa, Format, Plain, Storage
from rasm.rasters.files.images import ImageFile, read_codes, read_file
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [FORMATS]


def test_storage_clips_halves_at_their_largest_value_and_leaves_floats() -> None:
    """Halves hold up to 65504, and a value past it would read back as infinite."""
    extreme = numpy.array([[[-1e5, 0.5, 1e5, 1.0]]], dtype=numpy.float32)
    numpy.testing.assert_array_equal(Storage(depth=Depth.HALF).stored(extreme), [[[-65504.0, 0.5, 65504.0, 1.0]]])
    assert Storage(depth=Depth.FLOAT).stored(extreme) is extreme


@pytest.mark.parametrize("level", [45, 100, 450])
def test_the_brightest_pixels_read_back_finite_from_lossy_storage(tmp_path: pathlib.Path, ocio_config: PyOpenColorIO.Config, level: int) -> None:
    """Quantized block transforms overshoot, so sparks at the largest half would turn infinite without room above them."""
    sparks = numpy.where(numpy.random.default_rng(0).random((64, 64, 3)) < 0.5, 1e6, 0.0).astype(numpy.float32)
    path = tmp_path / "sparks.exr"
    storage = Storage(depth=Depth.HALF, compression=Dwa(level=level))
    settled(ImageFile(pixels=sparks, colorspace=REC709_SCENE).written(path, storage, {}, ocio_config))
    assert numpy.isfinite(settled(read_file(path, ocio_config)).pixels).all()


def test_format_resolution_depth_validation_and_compressions(tmp_path: pathlib.Path) -> None:
    """Format resolves writable suffixes, refuses unsupported extensions and depths, and lists valid codecs."""
    png = settled(Format.of(tmp_path / "shot.png"))
    exr = settled(Format.of(tmp_path / "shot.exr"))
    assert (png.name, exr.name) == ("png", "openexr")
    assert (settled(png.stored(Depth.UINT8)), settled(exr.stored(Depth.HALF))) == (Depth.UINT8, Depth.HALF)
    assert any(isinstance(c, Deflate) for c in png.compressions)
    assert any(isinstance(c, Dwa) for c in exr.compressions)
    for codec, lossy in ((Codec.HTJ2K256, False), (Codec.PIZ, False), (Codec.PXR24, True)):
        assert Plain(codec=codec).lossy is lossy

    refused(png.stored(Depth.FLOAT), Reason.OUTSIDE)
    refused(Format.of(tmp_path / "shot.not_a_real_format"), Reason.OUTSIDE)


def test_an_exr_records_every_codec_its_format_lists(tmp_path: pathlib.Path) -> None:
    """OpenImageIO writes ZIP for a codec its OpenEXR lacks, so the list names only codecs a written file reads back."""
    exr = settled(Format.of(tmp_path / "shot.exr"))
    listed = tuple(form.codec.value for form in exr.compressions if isinstance(form, Plain))

    def recorded(codec: str) -> str:
        spec = OpenImageIO.ImageSpec(4, 4, 3, OpenImageIO.HALF)
        spec.attribute("compression", codec)
        path = tmp_path / f"{codec}.exr"
        with closing(OpenImageIO.ImageOutput.create(str(path))) as output:
            output.open(str(path), spec)
            output.write_image(numpy.zeros((4, 4, 3), dtype=numpy.float32))
        with closing(OpenImageIO.ImageInput.open(str(path))) as image:
            return image.spec().get_string_attribute("compression")

    assert "piz" in listed
    assert tuple(map(recorded, listed)) == listed


def test_jpeg_generations_degrades_repeatedly_and_zero_count_is_identity() -> None:
    """Zero JPEG generations returns input unchanged; repeated low-quality cycles preserve shape and introduce loss."""
    rng = numpy.random.default_rng(12)
    rgb = rng.integers(0, 256, size=(16, 16, 3), dtype=numpy.uint8)
    numpy.testing.assert_array_equal(settled(formats.generations(rgb, quality=80, subsampling="4:4:4", count=0)), rgb)
    degraded = settled(formats.generations(rgb, quality=15, subsampling="4:2:0", count=4))
    assert degraded.shape == rgb.shape
    assert degraded.dtype == numpy.uint8
    assert not numpy.array_equal(degraded, rgb)


# --- [FILES]


def test_image_file_roundtrips_png_and_exr_with_tags_untagged_fallback_channels_and_codes(ocio_config: PyOpenColorIO.Config, tmp_path: pathlib.Path) -> None:
    """ImageFile writes CICP/colorInteropID tags, falls back via UNTAGGED roles, slices channels, and reads native codes."""
    plane = numpy.array([[[0.2, 0.4, 0.6, 1.0], [0.5, 0.25, 0.125, 0.5]], [[0.8, 0.2, 0.1, 0.0], [1.0, 0.5, 0.0, 1.0]]], dtype=numpy.float32)

    png_path = tmp_path / "display.png"
    display_img = ImageFile(pixels=plane, colorspace="sRGB - Display")
    settled(display_img.written(png_path, Storage(depth=Depth.UINT8, coding=Coding.ROUNDED), {"Artist": "Rasm"}, ocio_config))

    reloaded_png = settled(read_file(png_path, ocio_config))
    assert reloaded_png.colorspace == "sRGB Encoded Rec.709 (sRGB)"
    assert reloaded_png.header.get_string_attribute("Artist") == "Rasm"
    assert tuple(reloaded_png.header.getattribute("CICP")) == (1, 13, 0, 1)

    assert settled(read_file(png_path, ocio_config, channels=())).pixels.shape == (*plane.shape[:2], 0)
    swapped = settled(read_file(png_path, ocio_config, channels=(2, 0))).pixels
    numpy.testing.assert_array_equal(swapped, reloaded_png.pixels[..., (2, 0)])
    numpy.testing.assert_allclose(swapped[0, 0], plane[0, 0, (2, 0)], atol=1.0 / 255.0)

    (codes,) = settled(read_codes(png_path)).to_list()
    assert codes.dtype == numpy.uint8
    numpy.testing.assert_array_equal(codes[1, 0], [204, 51, 26, 0])

    exr_path = tmp_path / "scene.exr"
    hdr_plane = numpy.full((3, 5, 3), (2.5, 0.18, 0.05), dtype=numpy.float32)
    settled(ImageFile(pixels=hdr_plane, colorspace=REC709_SCENE).written(exr_path, Storage(depth=Depth.FLOAT, compression=Deflate()), {}, ocio_config))
    reloaded_exr = settled(read_file(exr_path, ocio_config))
    assert reloaded_exr.header.get_string_attribute("colorInteropID") == REC709_SCENE
    numpy.testing.assert_allclose(reloaded_exr.pixels, hdr_plane, atol=1e-6)
    assert settled(read_codes(exr_path)) is NOTHING
    assert [layer.name for layer in settled(Multilayer.read(exr_path)).layers] == [""]

    untagged_cfg = PyOpenColorIO.Config()
    untagged_cfg.setVersion(2, 0)
    for name in ("ByteSpace", "FloatSpace", "Fallback"):
        untagged_cfg.addColorSpace(PyOpenColorIO.ColorSpace(name=name))
    untagged_cfg.setRole("default_byte", "ByteSpace")
    untagged_cfg.setRole("default_float", "FloatSpace")
    rules = PyOpenColorIO.FileRules()
    rules.setDefaultRuleColorSpace("Fallback")
    untagged_cfg.setFileRules(rules)
    assert settled(read_file(png_path, untagged_cfg)).colorspace == "ByteSpace"
    assert settled(read_file(exr_path, untagged_cfg)).colorspace == "FloatSpace"

    rec2020_cfg = PyOpenColorIO.Config()
    rec2020_cfg.setVersion(2, 5)
    rec2020_disp = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_DISPLAY, name="Rec.2020", interopID="blender:g24_rec2020_display")
    rec2020_cfg.addColorSpace(rec2020_disp)
    rec2020_png = tmp_path / "rec2020.png"
    rec2020 = ImageFile(pixels=numpy.full((2, 2, 3), 0.5, dtype=numpy.float32), colorspace=rec2020_disp.getName())
    settled(rec2020.written(rec2020_png, Storage(depth=Depth.UINT8), {}, rec2020_cfg))
    cicp = settled(images.opened(rec2020_png, lambda image: Ok(tuple(image.spec().getattribute("CICP")))))
    assert cicp == (9, 14, 0, 1)


def test_reads_native_texture_mip_and_channel_order(tmp_path: pathlib.Path, ocio_config: PyOpenColorIO.Config) -> None:
    """Read the selected mip level in the requested channel order."""
    path = tmp_path / "pyramid.tx"
    row, col = numpy.mgrid[:8, :16].astype(numpy.float32)
    source = numpy.stack((col / 16, (row + col) / 32, (8 - row) / 8), axis=-1)
    assert OpenImageIO.ImageBufAlgo.make_texture(OpenImageIO.MakeTxTexture, OpenImageIO.ImageBuf(source), str(path))
    with closing(OpenImageIO.ImageInput.open(str(path))) as native:
        expected = native.read_image(0, 2, 0, 3, OpenImageIO.FLOAT)
        assert expected is not None, native.geterror()

    mip = settled(read_file(path, ocio_config, miplevel=2, channels=(2, 0, 2)))
    assert (mip.header.width, mip.header.height, mip.header.channelnames) == (4, 2, ("B", "R", "B"))
    numpy.testing.assert_array_equal(mip.pixels, expected[..., (2, 0, 2)])
    refused(read_file(path, ocio_config, miplevel=2, channels=(-1,)), Reason.OUTSIDE)
    refused(read_file(path, ocio_config, miplevel=8), Reason.ABSENT)
