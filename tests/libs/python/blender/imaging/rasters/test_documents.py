"""Layered TIFF and Digital Negative files as other programs read them."""

import pathlib

import numpy
from PIL import Image
from PIL.ExifTags import Base
import psdtags
import PyOpenColorIO
import pytest
import tifffile

from rasm.rasters.camera.lenses import Optics
from rasm.rasters.files.documents import Document, LayerGroup, LinearRaw, PixelLayer
from rasm.rasters.files.exif import Camera
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("dtype, unit", [(numpy.uint8, 3), (numpy.uint16, 251), (numpy.float32, 1 / 64)], ids=("8-bit", "16-bit", "float"))
def test_layered_tiff_preserves_unicode_tree_and_native_planes(ocio_config: PyOpenColorIO.Config, tmp_path: pathlib.Path, dtype: type[numpy.uint8 | numpy.uint16 | numpy.float32], unit: float) -> None:
    """Read each Photoshop channel independently before reconstructing the layer tree, whose base is one color over a small rectangle."""
    row, col = numpy.mgrid[:4, :6]
    color = (numpy.stack((3 * row + col, 31 - 4 * row - col, 11 + row + 2 * col), axis=-1) * unit).astype(dtype)
    alpha = ((1 + row + col) * unit).astype(dtype)
    mask = ((4 * row + col) * unit).astype(dtype)
    composite = numpy.concatenate((color, alpha[..., None]), axis=-1)
    base = PixelLayer(name="Base", color=color[1, 2], alpha=alpha[:2, :3], origin=(2, 1), mask=mask[:2, :3])
    child = PixelLayer(name="Masked_層", color=color[::-1, ::-1].copy(), alpha=alpha, mask=mask, mode=psdtags.PsdBlendMode.MULTIPLY, opacity=128 / 255, visible=False)
    doc = Document(layers=(base, LayerGroup(name="グループ", layers=(child,))), composite=composite, colorspace="sRGB - Display", density=96.0 / 0.0254)
    path = settled(doc.written(tmp_path / "layered.tif", ocio_config))
    with tifffile.TiffFile(path) as tif:
        page = tif.pages[0]
        assert isinstance(page, tifffile.TiffPage)
        numpy.testing.assert_array_equal(page.asarray(), composite, strict=True)
        assert tuple(page.extrasamples) == (tifffile.EXTRASAMPLE.UNASSALPHA,)
        stored = psdtags.TiffImageSourceData.frombytes(page.tags["ImageSourceData"].value).layers.layers
    assert [next(item.value for item in layer.info if isinstance(item, psdtags.PsdString)) for layer in stored] == ["Base", "</Layer group>", "Masked_層", "グループ"]
    masked = stored[2]
    assert (masked.opacity, masked.blendmode) == (128, child.mode)
    contents = {int(channel.channelid): channel.data for channel in masked.channels}
    assert contents.keys() == {-2, -1, 0, 1, 2}
    for channel, plane in zip((-2, -1, 0, 1, 2), (mask, alpha, *numpy.moveaxis(child.color, -1, 0)), strict=True):
        numpy.testing.assert_array_equal(contents[channel], plane.astype(plane.dtype.newbyteorder(">"), copy=False), strict=True)

    assert settled(Document.layer_names(path)) == ("Base", "Masked_層", "グループ")
    reread = settled(Document.read(path))
    assert reread.density == pytest.approx(doc.density)
    small, group = reread.layers
    assert isinstance(small, PixelLayer)
    assert isinstance(group, LayerGroup)
    (full,) = group.layers
    assert isinstance(full, PixelLayer)
    for found, written in ((small, base), (full, child)):
        assert (found.name, found.origin, found.mode, found.opacity, found.visible) == (written.name, written.origin, written.mode, written.opacity, written.visible)
        numpy.testing.assert_array_equal(found.color, numpy.broadcast_to(written.color, (*written.alpha.shape, 3)), strict=True)
        numpy.testing.assert_array_equal(found.alpha, written.alpha, strict=True)
        numpy.testing.assert_array_equal(found.mask, written.mask, strict=True)


def test_a_tiff_that_leaves_its_unit_out_counts_pixels_an_inch(tmp_path: pathlib.Path) -> None:
    """TIFF 6.0 takes inches where ResolutionUnit is missing."""
    path = tmp_path / "scan.tif"
    Image.fromarray(numpy.zeros((4, 4, 3), numpy.uint8)).save(path, tiffinfo={Base.XResolution: 300.0, Base.YResolution: 300.0})
    assert settled(Document.read(path)).density == pytest.approx(300 / 0.0254)


def test_linear_raw_writes_dng_tags_and_refuses_singular_basis(tmp_path: pathlib.Path) -> None:
    """The DNG specification takes ColorMatrix1 from XYZ to the camera, the inverse of the basis, exposure in stops and focal length in millimeters."""
    basis = numpy.array([[2.0, 1.0, 0.0], [0.0, 4.0, 2.0], [0.0, 0.0, 5.0]])
    frame = numpy.linspace(-0.125, 1.25, 72, dtype=numpy.float32).reshape(4, 6, 3)
    raw = LinearRaw(camera=Camera(make="Camera", model="Model A"), exposure=-1.5, optics=Optics(focal_length=0.05, f_number=2.8))
    with tifffile.TiffFile(settled(raw.written(tmp_path / "frame.dng", frame, basis))) as tif:
        page = tif.pages[0]
        assert isinstance(page, tifffile.TiffPage)
        assert (page.tags["Make"].value, page.tags["Model"].value) == ("Camera", "Model A")
        assert page.photometric == tifffile.PHOTOMETRIC.LINEAR_RAW
        assert tuple(page.tags["DNGVersion"].value) == (1, 4, 0, 0)
        matrix, exposure, focal_length = (numpy.divide(*numpy.reshape(page.tags[name].value, (-1, 2)).T) for name in ("ColorMatrix1", "BaselineExposure", "FocalLength"))
    numpy.testing.assert_allclose(matrix.reshape(3, 3), [[0.5, -0.125, 0.05], [0, 0.25, -0.1], [0, 0, 0.2]], atol=1e-12)
    assert (exposure[0], focal_length[0]) == (pytest.approx(-1.5, abs=1e-5), pytest.approx(50.0, abs=1e-4))
    assert len(refused(raw.written(tmp_path / "singular.dng", frame, numpy.zeros((3, 3))), Reason.FAILED)) == 1
