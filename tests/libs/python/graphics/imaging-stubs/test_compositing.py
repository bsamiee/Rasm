"""A compositing tool written against the generated stubs, whose calls ty and mypy check with no ignore."""

from pathlib import Path

import MaterialX
import mitsuba_oidn
import numpy
from numpy.typing import NDArray
import OpenEXR
import PyOpenColorIO

# --- [OPERATIONS] -----------------------------------------------------------------------


def color_space(config: PyOpenColorIO.Config, role: str, /) -> str:
    """Returns the color space a config gives a role, its default where the config has no such role."""
    space = config.getColorSpace(config.getCanonicalName(role))
    return config.getCanonicalName(PyOpenColorIO.ROLE_DEFAULT) if space is None else space.getName()


# --- [TESTS] ----------------------------------------------------------------------------


def test_plate_of_deep_and_flat_parts_reads_back(tmp_path: Path) -> None:
    """A part holds its channels by name, a deep one an array of samples per pixel."""
    path = tmp_path / "plate.exr"
    samples, beauty = numpy.array((1.25, 3.5), numpy.float32), numpy.full((2, 3, 3), 0.18, numpy.float32)
    depths = numpy.full((2, 3), None, dtype=object)
    depths[0, 1] = samples
    header = {"type": OpenEXR.deepscanline, "compression": OpenEXR.ZIPS_COMPRESSION}
    OpenEXR.File([OpenEXR.Part(header, {"Z": depths}, "deep"), OpenEXR.Part({}, {"RGB": OpenEXR.Channel(beauty)}, "beauty")]).write(str(path))
    assert OpenEXR.isOpenExrFile(str(path))
    with OpenEXR.File(str(path)) as file:
        assert [(part.name(), part.type()) for part in file.parts] == [("deep", OpenEXR.deepscanline), ("beauty", OpenEXR.scanlineimage)]
        numpy.testing.assert_array_equal(file.parts[0].channels["Z"].pixels[0, 1], samples, strict=True)
        numpy.testing.assert_array_equal(file.channels(1)["RGB"].pixels, beauty, strict=True)


def test_color_converts_through_a_config_without_the_role() -> None:
    """A role the config lacks falls back to its default space, and a transform one space holds can be handed to another."""
    config = PyOpenColorIO.Config.CreateRaw()
    pixels = numpy.array((0.18, 0.5, 1.0), numpy.float32)
    config.getProcessor(color_space(config, PyOpenColorIO.ROLE_COMPOSITING_LOG), color_space(config, PyOpenColorIO.ROLE_DATA)).getDefaultCPUProcessor().applyRGB(pixels)
    numpy.testing.assert_array_equal(pixels, numpy.array((0.18, 0.5, 1.0), numpy.float32))
    direction = PyOpenColorIO.COLORSPACE_DIR_TO_REFERENCE
    copied = PyOpenColorIO.ColorSpace(name="copied", toReference=PyOpenColorIO.ColorSpace().getTransform(direction))
    assert copied.getTransform(direction) is None


def test_material_is_written_and_read_by_path(tmp_path: Path) -> None:
    """Values go in and come out through the methods MaterialX adds in Python, files are named by text, and an absent child is None."""
    path = str(tmp_path / "surface.mtlx")
    document, copy = MaterialX.createDocument(), MaterialX.createDocument()
    document.addNode("standard_surface", "surface", "surfaceshader").setInputValue("base_color", MaterialX.Color3(0.18, 0.5, 1.0))
    MaterialX.writeToXmlFile(document, path)
    MaterialX.readFromXmlFile(copy, path)
    surface = copy.getChildOfType(MaterialX.Node, "surface")
    assert surface is not None
    assert surface.getInputValue("base_color") == MaterialX.Color3(0.18, 0.5, 1.0)
    assert surface.getInput("roughness") is None


def test_denoised_plate_keeps_its_type_and_reports_progress() -> None:
    """`denoise` answers the array kind it is given, and a filter calls its monitor with the share done."""
    device = mitsuba_oidn.Device(mitsuba_oidn.DeviceType.CPU)
    noisy = numpy.random.default_rng(7).random((32, 32, 3), numpy.float32)
    denoised: NDArray[numpy.float32] = mitsuba_oidn.denoise(noisy, hdr=True, device=device)
    assert (denoised.shape, denoised.dtype) == (noisy.shape, noisy.dtype)
    shares: list[float] = []

    def monitored(share: float) -> bool:
        shares.append(share)
        return True

    native, output = device.new_filter(), numpy.empty_like(noisy)
    native.set_image("color", noisy)
    native.set_image("output", output)
    native.hdr = True
    native.set_progress_monitor(monitored)
    native.execute()
    assert shares[-1] == 1.0
    numpy.testing.assert_allclose(output, denoised, rtol=1e-3, atol=1e-3)
