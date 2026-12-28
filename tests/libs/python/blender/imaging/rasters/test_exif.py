"""Statements of photographs, written by Pillow and read from headers."""

import pathlib

import numpy
from PIL import Image
from PIL.ExifTags import Base, IFD
from PIL.TiffImagePlugin import IFDRational
import pillow_heif
import pytest

from rasm.rasters.files.exif import Camera, Photograph
from rasm.rasters.files.photos import develop
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def stated() -> Image.Exif:
    """States a 50 mm lens focused at 2 m on a sensor 24 by 16 mm, 75 mm in full-frame terms, held upright by a turn of the camera."""
    exif = Image.Exif()
    exif.update({Base.Make: "NIKON CORPORATION", Base.Model: "NIKON D500", Base.Orientation: 6})
    exif.get_ifd(IFD.Exif).update({
        Base.ExposureTime: IFDRational(1, 200),
        Base.FNumber: IFDRational(28, 10),
        Base.ISOSpeedRatings: 400,
        Base.ExposureBiasValue: IFDRational(-2, 3),
        Base.ExposureMode: 2,
        Base.SubjectDistance: IFDRational(2, 1),
        Base.FocalLength: IFDRational(50, 1),
        Base.FocalLengthIn35mmFilm: 75,
        Base.ColorSpace: 1,
    })
    return exif


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_turned_photograph_states_its_scale_along_the_upright_columns(tmp_path: pathlib.Path, stated: Image.Exif) -> None:
    """The short side of the sensor lies across an upright picture, at 39 times its size for a lens of 50 mm focused at 2 m."""
    path = tmp_path / "turned.jpg"
    Image.fromarray(numpy.zeros((40, 60, 3), numpy.uint8)).save(path, exif=stated, dpi=(300, 150))
    photo = settled(Photograph.read(path))
    assert (photo.size, photo.camera.name, photo.profile, photo.bracketed) == ((40, 60), "NIKON D500", "sRGB", True)
    assert (photo.exposure_time, photo.f_number, photo.sensitivity, photo.bias) == pytest.approx((1 / 200, 2.8, 400.0, -2 / 3))
    assert (photo.focal_length, photo.equivalent_focal_length, photo.focus) == pytest.approx((0.05, 0.075, 2.0))
    assert photo.density == pytest.approx(150 / 0.0254)
    assert photo.width == pytest.approx(0.016 * 39)


def test_a_developed_photograph_keeps_its_exposure(tmp_path: pathlib.Path, stated: Image.Exif) -> None:
    """A TIFF developed from HEIC states the exposure of the photograph, its sensitivity included."""
    source = tmp_path / "phone.heic"
    del stated[Base.Orientation]
    pillow_heif.from_pillow(Image.fromarray(numpy.zeros((40, 60, 3), numpy.uint8))).save(source, exif=stated.tobytes())
    photo = settled(develop(source, tmp_path / "developed.tif").bind(Photograph.read))
    assert (photo.camera, photo.exposure_time, photo.f_number, photo.sensitivity) == (Camera(make="NIKON CORPORATION", model="NIKON D500"), pytest.approx(1 / 200), pytest.approx(2.8), 400.0)


def test_a_file_without_statements_leaves_every_value_out(tmp_path: pathlib.Path) -> None:
    """Zero stands for nothing in EXIF and never reaches a reader."""
    path = tmp_path / "plain.png"
    Image.fromarray(numpy.zeros((40, 60, 3), numpy.uint8)).save(path)
    photo = settled(Photograph.read(path))
    assert (photo.camera, photo.focal_length, photo.focus, photo.exposure_time, photo.sensitivity, photo.bias, photo.density, photo.width) == (Camera(), None, None, None, None, None, None, None)
