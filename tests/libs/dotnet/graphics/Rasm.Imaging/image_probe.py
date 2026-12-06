"""Read image exports and write EXR fixtures through independent codecs."""

from argparse import ArgumentParser
from importlib import import_module

import numpy as np
lazy import OpenImageIO

# --- [OPERATIONS] -----------------------------------------------------------------------


def _inspect_exr(path: str, /) -> None:
    openexr = import_module("OpenEXR")
    expected = {
        "R": np.array([[1, 0.5, 6], [1, 3, 1]], dtype=np.float16),
        "G": np.array([[0.5, 3, -2], [0.5, 6, 1.25]], dtype=np.float16),
        "B": np.array([[-0.25, 5, 1], [0.125, 2, -0.5]], dtype=np.float16),
        "A": np.array([[0.25, 0, 1], [0.5, 1, 0.125]], dtype=np.float16),
        "depth.Z": np.array([[1.0001, 72719, 4.25], [13.625, 3.75, 9.375]], dtype=np.float32),
    }

    with openexr.File(path, separate_channels=True) as image:
        np.testing.assert_equal(len(image.parts), 1, err_msg="part count")
        header = image.header()
        np.testing.assert_array_equal(header["dataWindow"], ((2, 1), (4, 2)), err_msg="dataWindow")
        np.testing.assert_array_equal(header["displayWindow"], ((0, 0), (6, 4)), err_msg="displayWindow")
        channels = image.channels()
        np.testing.assert_equal(sorted(channels), sorted(expected), err_msg="channel names")
        for name, samples in expected.items():
            actual = np.asarray(channels[name].pixels)
            np.testing.assert_array_equal(actual, samples, strict=True, err_msg=name)


def _write_exr(path: str, /) -> None:
    openexr = import_module("OpenEXR")
    header = {"dataWindow": ((4, -2), (6, -1)), "displayWindow": ((5, -3), (8, -1)), "compression": openexr.ZIP_COMPRESSION}
    channels = {
        "R": np.full((2, 3), 31, dtype=np.float16),
        "beauty.R": np.array([[7, 0.5, 3], [8, -0.5, 4]], dtype=np.float16),
        "beauty.G": np.array([[8, 3, -2], [9, 1.25, -1]], dtype=np.float16),
        "beauty.B": np.array([[9, 5, 6], [10, 1.5, 1.5]], dtype=np.float16),
        "beauty.A": np.array([[1, 0, 1], [1, 0.25, 0.5]], dtype=np.float16),
    }
    with openexr.File(header, channels) as image:
        image.write(path)


def _inspect_tiff(path: str, /) -> None:
    expected = np.zeros((3, 4, 4), dtype=np.uint16)
    expected[1, 1:3] = [[49151, 32768, 16384, 8192], [1, 57343, 4096, 0]]

    config = OpenImageIO.ImageSpec()
    config.attribute("oiio:UnassociatedAlpha", 1)
    image = OpenImageIO.ImageInput.open(path, config)
    assert image is not None, OpenImageIO.geterror()
    try:
        spec = image.spec()
        np.testing.assert_equal(image.format_name(), "tiff", err_msg="file format")
        np.testing.assert_equal(spec.channelnames, ("R", "G", "B", "A"), err_msg="channel names")
        np.testing.assert_equal(spec.get_int_attribute("oiio:BitsPerSample"), 16, err_msg="bits per sample")
        np.testing.assert_equal(spec.get_int_attribute("tiff:UnassociatedAlpha"), 1, err_msg="unassociated alpha")
        pixels = image.read_image(OpenImageIO.UNKNOWN)
        assert pixels is not None, image.geterror()
        np.testing.assert_array_equal(pixels, expected, strict=True, err_msg="native TIFF samples")
    finally:
        image.close()


# --- [COMPOSITION] ----------------------------------------------------------------------


def _main() -> None:
    parser = ArgumentParser()
    operations = parser.add_subparsers(required=True)
    for name, run in (("inspect-exr", _inspect_exr), ("write-exr", _write_exr), ("inspect-tiff", _inspect_tiff)):
        operation = operations.add_parser(name)
        operation.add_argument("path")
        operation.set_defaults(run=run)
    args = parser.parse_args()
    args.run(args.path)


if __name__ == "__main__":
    _main()
