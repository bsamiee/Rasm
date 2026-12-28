"""Color tags, codes and channels of image files, and storage that loses data."""

from contextlib import closing
import pathlib

from expression import NOTHING, Option, Some
import numpy
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.rasters.color.processors import REC709_SCENE
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.formats import Compression, Dwa, Format, Plain, Storage
from rasm.rasters.files.images import ImageFile, read_codes, read_file
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [FORMATS]


@pytest.mark.parametrize("compression", [NOTHING, Some(Dwa(level=100)), Some(Dwa(level=450))], ids=("lossless", "dwa-100", "dwa-450"))
def test_the_brightest_pixels_read_back_finite_from_half_floats(tmp_path: pathlib.Path, ocio_config: PyOpenColorIO.Config, compression: Option[Compression]) -> None:
    """Halves end at 65504, and quantized block transforms overshoot, so sparks turn infinite without room above them."""
    sparks = numpy.where(numpy.random.default_rng(0).random((64, 64, 3)) < 0.5, 1e6, 0.0).astype(numpy.float32)
    path = tmp_path / "sparks.exr"
    settled(ImageFile(pixels=sparks, colorspace=REC709_SCENE).written(path, Storage(depth=Depth.HALF, compression=compression), {}, ocio_config))
    assert numpy.isfinite(settled(read_file(path, ocio_config)).pixels).all()


def test_a_format_refuses_depths_and_suffixes_nobody_writes(tmp_path: pathlib.Path) -> None:
    """OpenImageIO alone would store a PNG of floats as integers without a word."""
    refused(settled(Format.of(tmp_path / "shot.png")).stored(Depth.FLOAT), Reason.OUTSIDE)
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


# --- [FILES]


def test_a_png_states_h273_color_and_keeps_what_zero_alpha_hides(tmp_path: pathlib.Path, ocio_config: PyOpenColorIO.Config) -> None:
    """PNG holds straight codes, so glow over a transparent pixel survives, and BT.709 primaries with the sRGB curve are 1 and 13 in H.273."""
    path = tmp_path / "display.png"
    plane = numpy.array([[[0.5, 0.25, 0.125, 0.5], [0.8, 0.2, 0.1, 0.0]]], dtype=numpy.float32)
    settled(ImageFile(pixels=plane, colorspace="sRGB - Display").written(path, Storage(depth=Depth.UINT8), {"Artist": "Somebody"}, ocio_config))
    header = settled(read_file(path, ocio_config)).header
    assert (header.get_string_attribute("Artist"), tuple(header.getattribute("CICP"))) == ("Somebody", (1, 13, 0, 1))
    (codes,) = settled(read_codes(path)).to_list()
    numpy.testing.assert_array_equal(codes, [[[255, 128, 64, 128], [204, 51, 26, 0]]])


def test_an_exr_states_its_interop_id_and_keeps_light_as_it_is(tmp_path: pathlib.Path, ocio_config: PyOpenColorIO.Config) -> None:
    """The Color Interop ID names scene-linear Rec.709 for any program, and floats have no codes."""
    path = tmp_path / "scene.exr"
    light = numpy.full((3, 5, 3), (2.5, 0.18, -0.05), dtype=numpy.float32)
    settled(ImageFile(pixels=light, colorspace=REC709_SCENE).written(path, Storage(), {}, ocio_config))
    reread = settled(read_file(path, ocio_config))
    assert reread.header.get_string_attribute("colorInteropID") == REC709_SCENE
    numpy.testing.assert_array_equal(reread.pixels, light)
    assert settled(read_codes(path)) is NOTHING


@pytest.mark.parametrize("name, depth, colorspace, role", [("codes.png", Depth.UINT8, "sRGB - Display", "default_byte"), ("light.exr", Depth.FLOAT, REC709_SCENE, "default_float")])
def test_a_file_whose_space_a_config_lacks_takes_the_role_of_its_depth(tmp_path: pathlib.Path, ocio_config: PyOpenColorIO.Config, name: str, depth: Depth, colorspace: str, role: str) -> None:
    """Blender's configs give bytes and floats a role each, which hold until a file rule says more than its default."""
    path = tmp_path / name
    settled(ImageFile(pixels=numpy.full((2, 2, 3), 0.5, dtype=numpy.float32), colorspace=colorspace).written(path, Storage(depth=depth), {}, ocio_config))
    config = PyOpenColorIO.Config()
    config.setVersion(2, 0)
    for space in ("default_byte", "default_float", "default_rule"):
        config.addColorSpace(PyOpenColorIO.ColorSpace(name=f"of {space}"))
    config.setRole("default_byte", "of default_byte")
    config.setRole("default_float", "of default_float")
    rules = PyOpenColorIO.FileRules()
    rules.setDefaultRuleColorSpace("of default_rule")
    config.setFileRules(rules)
    assert settled(read_file(path, config)).colorspace == f"of {role}"


def test_a_mip_level_of_a_texture_reads_its_channels_in_the_order_asked(tmp_path: pathlib.Path, ocio_config: PyOpenColorIO.Config) -> None:
    """Compare with the level OpenImageIO reads whole, and refuse a channel or level the file lacks."""
    path = tmp_path / "pyramid.tx"
    row, col = numpy.mgrid[:8, :16].astype(numpy.float32)
    source = numpy.stack((col / 16, (row + col) / 32, (8 - row) / 8), axis=-1)
    assert OpenImageIO.ImageBufAlgo.make_texture(OpenImageIO.MakeTxTexture, OpenImageIO.ImageBuf(source), str(path))
    with closing(OpenImageIO.ImageInput.open(str(path))) as native:
        whole = native.read_image(0, 2, 0, 3, OpenImageIO.FLOAT)
        assert whole is not None, native.geterror()

    level = settled(read_file(path, ocio_config, miplevel=2, channels=Some((2, 0, 2))))
    assert (level.header.width, level.header.height, level.header.channelnames) == (4, 2, ("B", "R", "B"))
    numpy.testing.assert_array_equal(level.pixels, whole[..., (2, 0, 2)])
    refused(read_file(path, ocio_config, channels=Some((-1,))), Reason.OUTSIDE)
    refused(read_file(path, ocio_config, miplevel=8), Reason.ABSENT)
