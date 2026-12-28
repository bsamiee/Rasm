"""Layered TIFF and Digital Negative output."""

import pathlib

from expression import Some
import numpy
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
    """Read each Photoshop channel independently before reconstructing the layer tree."""
    row, col = numpy.mgrid[:4, :6]
    color = (numpy.stack((3 * row + col, 31 - 4 * row - col, 11 + row + 2 * col), axis=-1) * unit).astype(dtype)
    alpha = ((1 + row + col) * unit).astype(dtype)
    mask = ((4 * row + col) * unit).astype(dtype)
    composite = numpy.concatenate((color, alpha[..., None]), axis=-1)
    masked_color = color[::-1, ::-1].copy()
    mode = psdtags.PsdBlendMode.MULTIPLY
    child = PixelLayer(name="Masked_層", color=masked_color, alpha=alpha, mask=Some(mask), mode=mode, opacity=128 / 255, visible=False)
    doc = Document(layers=(PixelLayer(name="Base", color=color, alpha=alpha), LayerGroup(name="グループ", layers=(child,))), composite=composite, colorspace="sRGB - Display", density=96.0 / 0.0254)
    out = settled(doc.written(tmp_path / "layered.tif", ocio_config))
    with tifffile.TiffFile(out) as tif:
        page = tif.pages[0]
        assert isinstance(page, tifffile.TiffPage)
        numpy.testing.assert_array_equal(page.asarray(), composite, strict=True)
        assert tuple(page.extrasamples) == (tifffile.EXTRASAMPLE.UNASSALPHA,)
        parsed = psdtags.TiffImageSourceData.frombytes(page.tags["ImageSourceData"].value)
        unicode_names = [next(item.value for item in layer.info if isinstance(item, psdtags.PsdString)) for layer in parsed.layers.layers]
        assert unicode_names == ["Base", "</Layer group>", "Masked_層", "グループ"]
        masked = parsed.layers.layers[2]
        assert (masked.opacity, masked.blendmode) == (128, mode)
        contents = {int(channel.channelid): channel.data for channel in masked.channels}
        assert contents.keys() == {-2, -1, 0, 1, 2}
        for channel, pixels in zip((-2, -1, 0, 1, 2), (mask, alpha, *numpy.moveaxis(masked_color, -1, 0)), strict=True):
            expected = pixels.astype(pixels.dtype.newbyteorder(">"), copy=False)
            numpy.testing.assert_array_equal(contents[channel], expected, strict=True)

    assert settled(Document.layer_names(out)) == ("Base", "Masked_層", "グループ")
    reread = settled(Document.read(out, colorspace=doc.colorspace))
    base, group = reread.layers
    assert isinstance(base, PixelLayer)
    assert isinstance(group, LayerGroup)
    (decoded,) = group.layers
    assert isinstance(decoded, PixelLayer)
    assert (group.name, decoded.name, decoded.mode, decoded.opacity, decoded.visible) == ("グループ", "Masked_層", mode, 128 / 255, False)
    assert reread.density == pytest.approx(96.0 / 0.0254)
    numpy.testing.assert_array_equal(decoded.color, masked_color, strict=True)
    numpy.testing.assert_array_equal(decoded.alpha, alpha, strict=True)
    numpy.testing.assert_array_equal(decoded.mask.to_list()[0], mask, strict=True)


def test_a_layer_of_one_color_keeps_its_rectangle_in_the_document(ocio_config: PyOpenColorIO.Config, tmp_path: pathlib.Path) -> None:
    """A small layer stores its own pixels alone and reads back where it was placed."""
    alpha = numpy.arange(1, 7, dtype=numpy.uint8).reshape(2, 3)
    tint = PixelLayer(name="Tint", color=numpy.array((10, 20, 30), dtype=numpy.uint8), alpha=alpha, origin=(4, 1), mask=Some(alpha[::-1]))
    doc = Document(layers=(tint,), composite=numpy.zeros((5, 9, 4), dtype=numpy.uint8), colorspace="sRGB - Display", density=2834.6)
    (layer,) = settled(Document.read(settled(doc.written(tmp_path / "tint.tif", ocio_config)))).layers
    assert isinstance(layer, PixelLayer)
    assert layer.origin == (4, 1)
    numpy.testing.assert_array_equal(layer.color, numpy.broadcast_to(tint.color, (2, 3, 3)))
    numpy.testing.assert_array_equal(layer.alpha, alpha)
    numpy.testing.assert_array_equal(layer.mask.to_list()[0], alpha[::-1])


def test_linear_raw_writes_dng_tags_and_refuses_singular_basis(tmp_path: pathlib.Path) -> None:
    """LinearRaw DNG writes DNGVersion, inverted ColorMatrix1, exposure, and optics tags, and refuses singular bases."""
    camera_basis = numpy.array([[2.0, 1.0, 0.0], [0.0, 4.0, 2.0], [0.0, 0.0, 5.0]])
    frame = numpy.linspace(-0.125, 1.25, 72, dtype=numpy.float32).reshape(4, 6, 3)
    raw = LinearRaw(camera=Camera(make="Camera", model="Model A"), exposure=-1.5, optics=Some(Optics(focal_length=0.05, f_number=2.8)))
    dng_path = tmp_path / "frame.dng"
    assert settled(raw.written(dng_path, frame, camera_basis)) == dng_path

    with tifffile.TiffFile(dng_path) as tif:
        page = tif.pages[0]
        assert isinstance(page, tifffile.TiffPage)
        tags = page.tags
        assert tags["Make"].value == "Camera"
        assert tags["Model"].value == "Model A"
        assert tags["PhotometricInterpretation"].value == tifffile.PHOTOMETRIC.LINEAR_RAW
        assert tuple(tags["DNGVersion"].value) == (1, 4, 0, 0)
        cm = numpy.array([num / den for num, den in zip(tags["ColorMatrix1"].value[0::2], tags["ColorMatrix1"].value[1::2])]).reshape(3, 3)
        numpy.testing.assert_allclose(cm, [[0.5, -0.125, 0.05], [0, 0.25, -0.1], [0, 0, 0.2]], atol=1e-12)
        exp_num, exp_den = tags["BaselineExposure"].value
        assert exp_num / exp_den == pytest.approx(-1.5, abs=1e-5)
        fl_num, fl_den = tags["FocalLength"].value
        assert fl_num / fl_den == pytest.approx(50.0, abs=1e-4)

    assert len(refused(raw.written(tmp_path / "singular.dng", frame, numpy.zeros((3, 3), dtype=numpy.float64)), Reason.FAILED)) == 1
