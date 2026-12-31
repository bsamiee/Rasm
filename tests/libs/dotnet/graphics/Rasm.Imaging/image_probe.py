# /// script
# requires-python = ">=3.15"
# dependencies = ["msgspec", "numpy", "openexr", "imaging-stubs", "openimageio", "pillow"]
#
# [tool.uv]
# prerelease = "allow"
#
# [tool.uv.sources]
# imaging-stubs = { path = "../../../../../libs/python/graphics/imaging-stubs" }
# ///
"""Independent codec oracle answering one JSON request per stdin line through OpenEXR, OpenImageIO, and LittleCMS."""

from collections.abc import Callable, Mapping
from contextlib import closing
import io
from itertools import accumulate, product
from math import prod
from pathlib import Path
import sys
from typing import Literal

import msgspec
import numpy
from numpy.typing import NDArray
import OpenEXR
from PIL import Image, ImageCms, JpegImagePlugin, PngImagePlugin
lazy import OpenImageIO

# --- [TYPES] ----------------------------------------------------------------------------

# --- [RECORDS]


class _Sample(msgspec.Struct, frozen=True):
    name: str
    gamut: str
    transfer: str
    pixels: tuple[tuple[float, ...], ...]
    tolerance: float = 1e-6
    alpha: Literal["Straight", "Associated", "Opaque"] = "Straight"


class _WriteChannel(msgspec.Struct, frozen=True):
    dtype: Literal["float16", "float32", "uint32"]
    height: int
    width: int
    values: tuple[float, ...]


# --- [REQUESTS]


class _ReadExr(msgspec.Struct, frozen=True, tag="read-exr", tag_field="op"):
    path: str

    def answered(self) -> dict[str, object]:
        with OpenEXR.File(self.path, separate_channels=True) as image:
            return {
                "parts": [
                    {
                        "name": part.header.get("name"),
                        "compression": part.header["compression"].name,
                        "dataWindow": numpy.asarray(part.header["dataWindow"], dtype=numpy.int64).tolist(),
                        "displayWindow": numpy.asarray(part.header["displayWindow"], dtype=numpy.int64).tolist(),
                        "attributes": {
                            key: value.decode("utf-8", errors="replace") if isinstance(value, bytes) else value
                            for key, value in part.header.items()
                            if isinstance(value, (str, bool, int, float, bytes))
                        },
                        "channels": {
                            name: {
                                "dtype": str(channel.pixels.dtype),
                                "height": channel.pixels.shape[0],
                                "width": channel.pixels.shape[1],
                                "values": channel.pixels.astype(numpy.float64).ravel().tolist(),
                            }
                            for name, channel in part.channels.items()
                        },
                    }
                    for part in image.parts
                ]
            }


class _WriteExr(msgspec.Struct, frozen=True, tag="write-exr", tag_field="op"):
    path: str
    header: Mapping[str, tuple[tuple[int, ...] | int | float, ...] | str | int | float | bool]
    channels: Mapping[str, _WriteChannel]

    def answered(self) -> dict[str, object]:
        header = {**self.header, "compression": OpenEXR.Compression.__members__[f"{str(self.header['compression']).upper()}_COMPRESSION"]}
        channels = {name: numpy.asarray(channel.values, dtype=channel.dtype).reshape((channel.height, channel.width)) for name, channel in self.channels.items()}
        with OpenEXR.File(header, channels) as image:
            image.write(self.path)
        return {"ok": True}


class _ReadImage(msgspec.Struct, frozen=True, rename="camel", tag="read-image", tag_field="op"):
    path: str
    unassociated_alpha: bool = False
    level: int = 0

    def answered(self) -> dict[str, object]:
        config = OpenImageIO.ImageSpec()
        config.attribute("oiio:UnassociatedAlpha", int(self.unassociated_alpha))
        with closing(_required(OpenImageIO.ImageInput.open(self.path, config), OpenImageIO.geterror)) as image:
            _required(image.seek_subimage(0, self.level), image.geterror)
            spec = image.spec()
            pixels = _required(image.read_image(0, self.level, 0, spec.nchannels, OpenImageIO.UNKNOWN), image.geterror)
            return {
                "format": image.format_name(),
                "width": spec.width,
                "height": spec.height,
                "channelNames": spec.channelnames,
                "bitsPerSample": spec.get_int_attribute("oiio:BitsPerSample"),
                "unassociatedAlpha": spec.get_int_attribute("tiff:UnassociatedAlpha"),
                "dtype": str(pixels.dtype),
                "pixels": pixels.astype(numpy.float64).ravel().tolist(),
                "attributes": {param.name: value for param in spec.extra_attribs if isinstance(value := param.value, (str, bool, int, float))},
            }


class _ReadIcc(msgspec.Struct, frozen=True, tag="read-icc", tag_field="op"):
    profile: bytes = msgspec.field(name="bytes")

    def answered(self) -> dict[str, object]:
        opened = ImageCms.getOpenProfile(io.BytesIO(self.profile))
        sample = Image.fromarray(numpy.array([[[0, 0, 0], [128, 128, 128], [255, 255, 255], [32, 128, 224]]], dtype=numpy.uint8))
        converted = ImageCms.buildTransform(opened, ImageCms.createProfile("sRGB"), sample.mode, sample.mode).apply(sample)
        return {
            "description": ImageCms.getProfileDescription(opened).strip(),
            "copyright": ImageCms.getProfileCopyright(opened).strip(),
            "colorSpace": str(opened.profile.xcolor_space).strip(),
            "connectionSpace": str(opened.profile.connection_space).strip(),
            "convertedSamples": converted.get_flattened_data(),
        }


class _ReadJpegHeader(msgspec.Struct, frozen=True, tag="read-jpeg-header", tag_field="op"):
    path: str

    def answered(self) -> dict[str, object]:
        with JpegImagePlugin.JpegImageFile(self.path) as image:
            return {"factors": [*(x, y) for _, x, y, _ in image.layer], "adobeTransform": image.info.get("adobe_transform")}


class _WriteSamples(msgspec.Struct, frozen=True, tag="write-samples", tag_field="op"):
    folder: str

    def answered(self) -> dict[str, object]:
        rgba = numpy.array([[[255, 255, 255, 0], [200, 100, 50, 128], [12, 34, 56, 255]]], dtype=numpy.uint8)
        rgb = rgba[..., :3]
        video = numpy.array([[[16, 126, 235], [235, 16, 60]]], dtype=numpy.uint8)
        inked = Image.new("CMYK", (8, 8), (255, 0, 255, 0))
        floats = numpy.array([[[0.25, 0.5, 0.75, 1.0], [0.125, 0.0625, 0.5, 0.5]]], dtype=numpy.float32)
        tints = ((-37.0, -50.0, 55.0), (74.0, -3.0, 48.0), (-5.0, 93.0, 89.0), (0.0, 0.0, 16.0))
        full = numpy.iinfo(numpy.uint8).max
        ramp = bytes(range(full + 1))
        srgb = ("standard-rgb", "srgb")

        def lab(on: tuple[int, ...], /) -> bytes:
            laid = [tint for tint, used in zip(tints, on, strict=True) if used]
            lightness = prod(tint[2] / 100.0 for tint in laid)
            return bytes((round(lightness * full), *(round(128 + sum(tint[axis] for tint in laid) * lightness) for axis in range(2))))

        inputs, outputs = len(tints), len(tints[0])
        table = b"mft1" + bytes(4) + bytes((inputs, outputs, 2, 0)) + _fixed(1, 0, 0, 0, 1, 0, 0, 0, 1) + ramp * inputs + b"".join(map(lab, product((0, 1), repeat=inputs))) + ramp * outputs
        press = _profile("Press", b"prtr", b"CMYK", b"Lab ", {b"A2B0": table, b"A2B1": table})
        proof = ImageCms.buildTransform(ImageCms.getOpenProfile(io.BytesIO(press)), ImageCms.createProfile("sRGB"), inked.mode, "RGB", ImageCms.Intent.RELATIVE_COLORIMETRIC)
        printed = _coded(numpy.asarray(proof.apply(inked)), full)
        folder = Path(self.folder)
        scene = _coded(floats, 1)

        def png(
            name: str, gamut: str, transfer: str, pixels: NDArray[numpy.uint8], chunks: Mapping[bytes, bytes], /, *, icc_profile: bytes | None = None, black: int = 0, white: int = full
        ) -> _Sample:
            info = PngImagePlugin.PngInfo()
            for chunk, data in chunks.items():
                info.add(chunk, data)
            Image.fromarray(pixels).save(folder / name, pnginfo=info, icc_profile=icc_profile)
            return _Sample(name, gamut, transfer, _coded(numpy.clip(pixels, black, white) - black, white - black), alpha="Straight" if pixels.shape[-1] == 4 else "Opaque")

        def unassociated(sample: _Sample, pixels: NDArray[numpy.uint16 | numpy.float32], /) -> _Sample:
            image = OpenImageIO.ImageBuf(pixels)
            image.specmod().attribute("oiio:UnassociatedAlpha", 1)
            _required(image.write(str(folder / sample.name)), image.geterror)
            return sample

        def exr(name: str, gamut: str, header: Mapping[str, object], /) -> _Sample:
            with OpenEXR.File(dict(header), {"RGBA": floats}) as image:
                image.write(str(folder / name))
            return _Sample(name, gamut, "linear", scene, alpha="Associated")

        jpeg, tiff = folder / "press.jpg", folder / "press.tif"
        inked.save(jpeg, quality=100, icc_profile=press)
        inked.save(tiff, icc_profile=press)
        return {
            "samples": (
                png("plain.png", *srgb, rgba, {}),
                png("linear.png", "standard-rgb", "linear", rgba, {b"gAMA": (100000).to_bytes(4, "big")}),
                png("pq.png", "rec2020", "pq:203", rgb, {b"cICP": bytes((9, 16, 0, 1))}),
                png("video.png", "display-p3", "srgb", video, {b"cICP": bytes((12, 13, 0, 0))}, black=16, white=235),
                png("p3.png", "display-p3", "gamma:2", rgb, {}, icc_profile=_p3_profile()),
                unassociated(_Sample("wide.png", *srgb, _coded(rgba, full)), rgba.astype(numpy.uint16) * (numpy.iinfo(numpy.uint16).max // full)),
                *(_Sample(path.name, *srgb, printed, tolerance=2 / full, alpha="Opaque") for path in (jpeg, tiff)),
                unassociated(_Sample("float.tif", "standard-rgb", "linear", scene), floats),
                exr("acescg.exr", "acescg", {"chromaticities": (0.713, 0.293, 0.165, 0.83, 0.128, 0.044, 0.32168, 0.33767)}),
                exr("archive.exr", "aces20651", {"acesImageContainerFlag": 1}),
            )
        }


# --- [VALUES] ---------------------------------------------------------------------------

_REQUESTS = msgspec.json.Decoder(_ReadExr | _WriteExr | _ReadImage | _ReadIcc | _ReadJpegHeader | _WriteSamples)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _required[T](value: T | None, error: Callable[[], str], /) -> T:
    if value is None or value is False:
        raise RuntimeError(error())
    return value


def _fixed(*values: float) -> bytes:
    return b"".join(round(value * 65536).to_bytes(4, "big", signed=True) for value in values)


def _profile(text: str, kind: bytes, space: bytes, connection: bytes, fields: Mapping[bytes, bytes], /) -> bytes:
    raw = text.encode() + b"\0"
    white = _fixed(0.9642, 1.0, 0.8249)
    tags = {b"desc": b"desc" + bytes(4) + len(raw).to_bytes(4, "big") + raw + bytes(78), b"cprt": b"text" + bytes(4) + raw, b"wtpt": b"XYZ " + bytes(4) + white, **fields}
    header = bytes(4) + bytes.fromhex("02400000") + kind + space + connection + bytes(12) + b"acsp" + bytes(28) + white + bytes(48)
    padded = tuple(data + bytes(-len(data) % 4) for data in tags.values())
    starts = accumulate(map(len, padded), initial=8 + len(header) + 12 * len(tags))
    table = b"".join(name + start.to_bytes(4, "big") + len(data).to_bytes(4, "big") for (name, data), start in zip(tags.items(), starts, strict=False))
    body = len(tags).to_bytes(4, "big") + table + b"".join(padded)
    return (4 + len(header) + len(body)).to_bytes(4, "big") + header + body


def _p3_profile() -> bytes:
    curve = b"curv" + bytes(4) + (1).to_bytes(4, "big") + (2 * 256).to_bytes(2, "big")
    return _profile(
        "P3 gamma 2",
        b"mntr",
        b"RGB ",
        b"XYZ ",
        {
            b"rXYZ": b"XYZ " + bytes(4) + _fixed(0.51512, 0.2412, -0.00105),
            b"gXYZ": b"XYZ " + bytes(4) + _fixed(0.29198, 0.69225, 0.04189),
            b"bXYZ": b"XYZ " + bytes(4) + _fixed(0.1571, 0.06657, 0.78407),
            **dict.fromkeys((b"rTRC", b"gTRC", b"bTRC"), curve),
        },
    )


def _coded(pixels: NDArray[numpy.uint8 | numpy.float32], levels: int, /) -> tuple[tuple[float, ...], ...]:
    wide = pixels.reshape(-1, pixels.shape[-1]).astype(numpy.float64) / levels
    return tuple(map(tuple, numpy.pad(wide, ((0, 0), (0, 4 - wide.shape[1])), constant_values=1).tolist()))


def _replied(line: str, /) -> str:
    try:
        reply = {"ok": True, "result": _REQUESTS.decode(line).answered()}
    except (ImageCms.PyCMSError, KeyError, OSError, ValueError, RuntimeError, msgspec.DecodeError) as error:
        reply = {"ok": False, "error": f"{type(error).__name__}: {error}"}
    return f"{msgspec.json.encode(reply).decode()}\n"


# --- [ENTRY_POINTS] ---------------------------------------------------------------------

if __name__ == "__main__":
    with open(sys.stdout.fileno(), "w", encoding="utf-8", buffering=1, closefd=False) as replies:
        replies.writelines(map(_replied, filter(None, map(str.strip, sys.stdin))))
