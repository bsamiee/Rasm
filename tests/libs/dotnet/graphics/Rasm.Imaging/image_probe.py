# /// script
# requires-python = ">=3.15"
# dependencies = ["expression", "msgspec", "numpy", "openexr", "openexr-stubs", "openimageio", "pillow"]
#
# [tool.uv]
# prerelease = "allow"
#
# [tool.uv.sources]
# openexr-stubs = { path = "../../../../../libs/python/graphics/openexr-stubs" }
# ///
"""Independent codec oracle answering one JSON request per stdin line through OpenEXR, OpenImageIO, and LittleCMS."""

import base64
from collections.abc import Callable, Mapping
from contextlib import closing
import io
from itertools import accumulate, product
from math import prod
from pathlib import Path
import sys
from typing import Final, Literal

from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenEXR
from PIL import Image, ImageCms, PngImagePlugin
lazy import OpenImageIO

# --- [MODELS] ---------------------------------------------------------------------------


class _Sample(msgspec.Struct, frozen=True, rename="camel"):
    name: str
    gamut: str
    transfer: str
    pixels: tuple[tuple[float, ...], ...]
    tolerance: float = 1e-6
    associated: bool = False


class _WriteChannel(msgspec.Struct, frozen=True):
    dtype: Literal["float16", "float32", "uint32"]
    height: int
    width: int
    values: tuple[float, ...]


class _ReadExr(msgspec.Struct, frozen=True, tag="read-exr", tag_field="op"):
    path: str

    def answered(self) -> dict[str, object]:
        with OpenEXR.File(self.path, separate_channels=True) as image:
            return {
                "parts": [
                    {
                        "name": part.header.get("name"),
                        "compression": int(part.header["compression"]),
                        "dataWindow": numpy.asarray(part.header["dataWindow"], dtype=numpy.int64).tolist(),
                        "displayWindow": numpy.asarray(part.header["displayWindow"], dtype=numpy.int64).tolist(),
                        "attributes": {
                            key: value.decode("utf-8", errors="replace") if isinstance(value, bytes) else value
                            for key, value in part.header.items()
                            if isinstance(value, (str, bool, int, float, bytes))
                        },
                        "channels": {
                            str(name): {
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
        match self.header:
            case {"compression": str(name), **rest}:
                header = {**rest, "compression": OpenEXR.Compression.__members__[f"{'NO' if name == 'none' else name.upper()}_COMPRESSION"]}
            case _:
                header = dict(self.header)
        channels = {name: numpy.asarray(channel.values, dtype=channel.dtype).reshape((channel.height, channel.width)) for name, channel in self.channels.items()}
        with OpenEXR.File(header, channels) as image:
            image.write(self.path)
        return {"ok": True}


class _ReadImage(msgspec.Struct, frozen=True, rename="camel", tag="read-image", tag_field="op"):
    path: str
    unassociated_alpha: bool = False

    def answered(self) -> dict[str, object]:
        config = OpenImageIO.ImageSpec()
        config.attribute("oiio:UnassociatedAlpha", int(self.unassociated_alpha))
        with closing(_required(OpenImageIO.ImageInput.open(self.path, config), OpenImageIO.geterror)) as image:
            spec = image.spec()
            pixels = numpy.asarray(_required(image.read_image(OpenImageIO.UNKNOWN), image.geterror))
            return {
                "format": image.format_name(),
                "width": int(spec.width),
                "height": int(spec.height),
                "channelNames": list(spec.channelnames),
                "bitsPerSample": spec.get_int_attribute("oiio:BitsPerSample"),
                "unassociatedAlpha": spec.get_int_attribute("tiff:UnassociatedAlpha"),
                "dtype": str(pixels.dtype),
                "pixels": pixels.astype(numpy.float64).ravel().tolist(),
                "attributes": {param.name: value for param in spec.extra_attribs for value in (param.value,) if isinstance(value, (str, bool, int, float))},
            }


class _ReadIcc(msgspec.Struct, frozen=True, tag="read-icc", tag_field="op"):
    bytes: str

    def answered(self) -> dict[str, object]:
        opened = ImageCms.getOpenProfile(io.BytesIO(base64.b64decode(self.bytes)))
        sample = Image.new("RGB", (3, 1))
        sample.putdata([(0, 0, 0), (128, 128, 128), (255, 255, 255)])
        converted = ImageCms.applyTransform(sample, ImageCms.buildTransformFromOpenProfiles(opened, ImageCms.createProfile("sRGB"), "RGB", "RGB"))
        assert converted is not None
        return {
            "description": ImageCms.getProfileDescription(opened).strip(),
            "copyright": ImageCms.getProfileCopyright(opened).strip(),
            "colorSpace": str(opened.profile.xcolor_space).strip(),
            "connectionSpace": str(opened.profile.connection_space).strip(),
            "convertedSamples": numpy.asarray(converted, dtype=numpy.int64).reshape(-1, 3).tolist(),
        }


class _WriteSamples(msgspec.Struct, frozen=True, tag="write-samples", tag_field="op"):
    folder: str

    def answered(self) -> dict[str, object]:
        rgba = numpy.array([[[255, 255, 255, 0], [200, 100, 50, 128], [12, 34, 56, 255]]], dtype=numpy.uint8)
        rgb = rgba[..., :3]
        inked = numpy.full((8, 8, 4), (255, 0, 255, 0), dtype=numpy.uint8)
        solid = numpy.full((8, 8, 3), (200, 100, 50), dtype=numpy.uint8)
        floats = numpy.array([[[0.25, 0.5, 0.75, 1.0], [0.125, 0.0625, 0.5, 0.5]]], dtype=numpy.float32)
        tints = ((-37.0, -50.0, 55.0), (74.0, -3.0, 48.0), (-5.0, 93.0, 89.0), (0.0, 0.0, 16.0))
        ramp = bytes(range(256))
        srgb = ("standard-rgb", "srgb")

        def lab(on: tuple[int, ...], /) -> bytes:
            laid = [tints[ink] for ink, used in enumerate(on) if used]
            lightness = 100.0 * prod(tint[2] / 100.0 for tint in laid)
            return bytes((round(lightness * 2.55), round(128 + sum(tint[0] for tint in laid) * lightness / 100.0), round(128 + sum(tint[1] for tint in laid) * lightness / 100.0)))

        table = b"mft1" + bytes(4) + bytes((4, 3, 2, 0)) + _fixed(1, 0, 0, 0, 1, 0, 0, 0, 1) + ramp * 4 + b"".join(map(lab, product((0, 1), repeat=4))) + ramp * 3
        press = _profile(b"prtr", b"CMYK", b"Lab ", _named("Press") | {b"wtpt": b"XYZ " + bytes(4) + _fixed(0.9642, 1.0, 0.8249), b"A2B0": table, b"A2B1": table})
        proofed = ImageCms.profileToProfile(
            Image.fromarray(inked, "CMYK"), ImageCms.ImageCmsProfile(io.BytesIO(press)), ImageCms.createProfile("sRGB"), renderingIntent=ImageCms.Intent.RELATIVE_COLORIMETRIC, outputMode="RGB"
        )
        assert proofed is not None
        printed = _coded(numpy.asarray(proofed), 255)
        folder = Path(self.folder)

        def png(name: str, pixels: NDArray[numpy.uint8], chunks: Mapping[bytes, bytes], /, *, icc_profile: bytes | None = None) -> None:
            info = PngImagePlugin.PngInfo()
            info.chunks.extend((chunk, data, False) for chunk, data in chunks.items())
            Image.fromarray(pixels).save(folder / name, pnginfo=info, icc_profile=icc_profile)

        def unassociated(name: str, pixels: NDArray[numpy.uint16 | numpy.float32], kind: OpenImageIO.BASETYPE, /) -> None:
            spec = OpenImageIO.ImageSpec(pixels.shape[1], pixels.shape[0], pixels.shape[2], kind)
            spec.attribute("oiio:UnassociatedAlpha", 1)
            target = str(folder / name)
            with closing(_required(OpenImageIO.ImageOutput.create(target), OpenImageIO.geterror)) as output:
                _required(output.open(target, spec), output.geterror)
                _required(output.write_image(pixels), output.geterror)

        def exr(name: str, header: Mapping[str, object], /) -> None:
            with OpenEXR.File(dict(header), {lane: floats[..., index].copy() for index, lane in enumerate("RGBA")}) as image:
                image.write(str(folder / name))

        png("plain.png", rgba, {})
        png("linear.png", rgba, {b"gAMA": (100000).to_bytes(4, "big")})
        png("pq.png", rgb, {b"cICP": bytes((9, 16, 0, 1))})
        png("video.png", numpy.array([[[16, 126, 235], [235, 16, 60]]], dtype=numpy.uint8), {b"cICP": bytes((12, 13, 0, 0))})
        png("p3.png", rgb, {}, icc_profile=_p3_profile())
        unassociated("wide.png", rgba.astype(numpy.uint16) * 257, OpenImageIO.UINT16)
        Image.fromarray(solid).save(folder / "plain.jpg", quality=100, subsampling=0)
        Image.fromarray(inked, "CMYK").save(folder / "press.jpg", quality=100, icc_profile=press)
        Image.fromarray(inked, "CMYK").save(folder / "press.tif", icc_profile=press)
        Image.fromarray(rgb).save(folder / "big.tif", big_tiff=True, icc_profile=_p3_profile())
        unassociated("float.tif", floats, OpenImageIO.FLOAT)
        exr("acescg.exr", {"chromaticities": (0.713, 0.293, 0.165, 0.83, 0.128, 0.044, 0.32168, 0.33767)})
        exr("archive.exr", {"acesImageContainerFlag": 1})
        exr("named.exr", {"name": "beauty", "type": OpenEXR.scanlineimage})

        scene = _coded(floats, 1)
        return {
            "samples": (
                _Sample("plain.png", *srgb, _coded(rgba, 255)),
                _Sample("linear.png", "standard-rgb", "linear", _coded(rgba, 255)),
                _Sample("pq.png", "rec2020", "pq:203", _coded(rgb, 255)),
                _Sample("video.png", "display-p3", "srgb", ((0.0, 110 / 219, 1.0, 1.0), (1.0, 0.0, 44 / 219, 1.0))),
                _Sample("p3.png", "display-p3", "gamma:2", _coded(rgb, 255)),
                _Sample("wide.png", *srgb, _coded(rgba, 255)),
                _Sample("plain.jpg", *srgb, _coded(solid, 255), tolerance=1.5 / 255),
                _Sample("press.jpg", *srgb, printed, tolerance=2 / 255),
                _Sample("press.tif", *srgb, printed, tolerance=2 / 255),
                _Sample("big.tif", "display-p3", "gamma:2", _coded(rgb, 255)),
                _Sample("float.tif", "standard-rgb", "linear", scene),
                _Sample("acescg.exr", "acescg", "linear", scene, associated=True),
                _Sample("archive.exr", "aces20651", "linear", scene, associated=True),
                _Sample("named.exr", "standard-rgb", "linear", scene, associated=True),
            )
        }


# --- [OPERATIONS] -----------------------------------------------------------------------


def _required[T](value: T | None, error: Callable[[], str], /) -> T:
    match value:
        case None | False:
            raise RuntimeError(error())
        case _:
            return value


def _fixed(*values: float) -> bytes:
    return b"".join(round(value * 65536).to_bytes(4, "big", signed=True) for value in values)


def _profile(kind: bytes, space: bytes, connection: bytes, tags: Mapping[bytes, bytes], /) -> bytes:
    padded = {name: data + bytes(-len(data) % 4) for name, data in tags.items()}
    starts = accumulate((len(data) for data in padded.values()), initial=132 + 12 * len(padded))
    table = b"".join(name + start.to_bytes(4, "big") + len(data).to_bytes(4, "big") for (name, data), start in zip(padded.items(), starts, strict=False))
    body = len(padded).to_bytes(4, "big") + table + b"".join(padded.values())
    header = bytes(4) + bytes.fromhex("02400000") + kind + space + connection + bytes(12) + b"acsp" + bytes(28) + _fixed(0.9642, 1.0, 0.8249) + bytes(48)
    return (128 + len(body)).to_bytes(4, "big") + header + body


def _named(text: str, /) -> dict[bytes, bytes]:
    raw = text.encode() + b"\0"
    return {b"desc": b"desc" + bytes(4) + len(raw).to_bytes(4, "big") + raw + bytes(78), b"cprt": b"text" + bytes(4) + raw}


def _p3_profile() -> bytes:
    curve = b"curv" + bytes(4) + (1).to_bytes(4, "big") + (2 * 256).to_bytes(2, "big")
    return _profile(
        b"mntr",
        b"RGB ",
        b"XYZ ",
        _named("P3 gamma 2")
        | {
            b"wtpt": b"XYZ " + bytes(4) + _fixed(0.9642, 1.0, 0.8249),
            b"rXYZ": b"XYZ " + bytes(4) + _fixed(0.51512, 0.2412, -0.00105),
            b"gXYZ": b"XYZ " + bytes(4) + _fixed(0.29198, 0.69225, 0.04189),
            b"bXYZ": b"XYZ " + bytes(4) + _fixed(0.1571, 0.06657, 0.78407),
            b"rTRC": curve,
            b"gTRC": curve,
            b"bTRC": curve,
        },
    )


def _coded(pixels: NDArray[numpy.uint8 | numpy.float32], levels: int, /) -> tuple[tuple[float, ...], ...]:
    wide = pixels.reshape(-1, pixels.shape[-1]).astype(numpy.float64) / levels
    return tuple((*row[:3], row[3] if len(row) == 4 else 1.0) for row in wide.tolist())


# --- [COMPOSITION] ----------------------------------------------------------------------

_REQUESTS: Final = msgspec.json.Decoder(_ReadExr | _WriteExr | _ReadImage | _ReadIcc | _WriteSamples)


@catch(exception=KeyError)
@catch(exception=OSError)
@catch(exception=ValueError)
@catch(exception=RuntimeError)
def _answered(line: str, /) -> object:
    return _REQUESTS.decode(line).answered()


def _replied(line: str, /) -> str:
    reply = _answered(line).map(lambda result: {"ok": True, "result": result}).map_error(lambda error: {"ok": False, "error": f"{type(error).__name__}: {error}"}).merge()
    return f"{msgspec.json.encode(reply).decode()}\n"


def _main() -> None:
    with open(sys.stdout.fileno(), "w", encoding="utf-8", buffering=1, closefd=False) as replies:
        replies.writelines(map(_replied, filter(None, map(str.strip, sys.stdin))))


if __name__ == "__main__":
    _main()
