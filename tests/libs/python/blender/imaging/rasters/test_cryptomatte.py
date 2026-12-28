"""Cryptomatte coverage and OpenEXR ID manifests."""

from contextlib import closing
import pathlib
import struct
import zlib

from expression import Some
import numpy
from numpy.typing import NDArray
import OpenImageIO
import pytest

from rasm.rasters.files.cryptomatte import Matte
from rasm.rasters.files.manifests import IdLifetime
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_cryptomatte_clamps_exponents_partitions_views_computes_coverage_and_refuses_bad_manifests(tmp_path: pathlib.Path) -> None:
    """Cryptomatte flips a bit of a hash whose exponent would make it zero, infinite or NaN, and its manifest keeps the hash as it was."""
    floor, hero = 0x00923456, 0xFF654321

    def ranks(primary: int, secondary: int) -> NDArray[numpy.float32]:
        plane = numpy.zeros((2, 3, 8), dtype=numpy.float32)
        plane.view(numpy.uint32)[0, 1, (0, 2, 4)] = primary, secondary, primary
        plane.view(numpy.uint32)[1, 2, 2] = secondary
        plane[0, 1, (1, 3, 5)] = 0.375, 0.25, 0.125
        plane[1, 2, 3] = 0.625
        return plane

    def part(view: str) -> OpenImageIO.ImageSpec:
        spec = OpenImageIO.ImageSpec(3, 2, 8, OpenImageIO.FLOAT)
        spec.channelnames = tuple(f"CryptoObject{rank:02}.{component}" for rank in range(2) for component in "RGBA")
        spec.attribute("name", view)
        spec.attribute("view", view)
        spec.attribute("cryptomatte/abc1234/name", "CryptoObject")
        spec.attribute("cryptomatte/abc1234/manifest", '{"floor": "00123456", "hero": "ffe54321"}')
        return spec

    path, parts = tmp_path / "crypto.exr", [part("left"), part("right")]
    with closing(OpenImageIO.ImageOutput.create(str(path))) as output:
        assert output.open(str(path), parts)
        assert output.write_image(ranks(floor, hero))
        assert output.open(str(path), parts[1], "AppendSubimage")
        assert output.write_image(ranks(hero, floor))

    file = settled(Multilayer.read(path))
    mattes = {matte.view: matte for matte in settled(Matte.found(file, header=file.parts[0]))}
    assert mattes.keys() == {Some("left"), Some("right")}
    assert mattes[Some("left")].ids == {"floor": floor, "hero": hero}
    left, right = (settled(mattes[Some(view)].read()) for view in ("left", "right"))
    numpy.testing.assert_array_equal(left.coverage({"floor", "unknown"}), [[0, 0.5, 0], [0, 0, 0]])
    numpy.testing.assert_array_equal(right.coverage({"floor", "unknown"}), [[0, 0.25, 0], [0, 0, 0.625]])
    assert left.areas() == pytest.approx({"floor": 0.5 / 6, "hero": 0.875 / 6})
    shown = left.shown()
    assert [(matte.name, matte.origin) for matte in shown] == [("floor", (1, 0)), ("hero", (1, 0))]
    numpy.testing.assert_array_equal(shown[0].coverage, [[0.5]])
    numpy.testing.assert_array_equal(shown[1].coverage, [[0.25, 0], [0, 0.625]])

    unreadable = OpenImageIO.ImageSpec(file.parts[0])
    unreadable.attribute("cryptomatte/abc1234/manifest", '{"bad": "not8hex!"}')
    assert len(refused(Matte.found(file, header=unreadable), Reason.UNREADABLE)) == 1
    joined = OpenImageIO.ImageSpec(file.parts[0])
    joined.attribute("multiView", OpenImageIO.TypeDesc("string[2]"), ["left", "right"])
    assert len(refused(Matte.found(Multilayer(path=path, parts={0: joined}), header=file.parts[0]), Reason.OUTSIDE)) == 1


def test_id_manifest_reads_packed_groups_and_variable_length_deltas(tmp_path: pathlib.Path) -> None:
    """Decode packed ID groups whose deltas cross byte boundaries."""
    groups = ((b"Crypto64", 0, struct.pack("<QBQ", 0x100000001, 0, 1)), (b"Crypto32", 1, struct.pack("<IBI", 0x12345678, 0, 1)), (b"CryptoVar", 2, bytes((0x85, 0x02, 0, 1))))
    payload = struct.pack("<IiBB10sB7siiii", 0, 2, 10, 8, b"asset/hero", 6, b"villain", 1, 0, 1, len(groups)) + b"".join(
        struct.pack("<iB", 1, len(channel)) + channel + struct.pack("<iB4sBI14sI6sBi", 1, 4, b"name", lifetime, 14, b"murmurhash3_32", 6, b"uint32", scheme, 2) + entries + b"\x01"
        for scheme, (channel, lifetime, entries) in enumerate(groups)
    )
    packed = struct.pack("<Q", len(payload)) + zlib.compress(payload)
    spec = OpenImageIO.ImageSpec(2, 2, 3, OpenImageIO.FLOAT)
    spec.attribute("openexr:compressedIDManifest", OpenImageIO.TypeDesc(f"uint8[{len(packed)}]"), numpy.frombuffer(packed, dtype=numpy.uint8))
    (manifest,) = settled(Multilayer(path=tmp_path / "manifest.exr", parts={0: spec}).id_manifest(0)).to_list()
    assert [(group.lifetime, dict(group.entries)) for group in manifest.groups] == [
        (lifetime, {first: ("asset/hero",), first + 1: ("asset/villain",)}) for lifetime, first in ((IdLifetime.FRAME, 0x100000001), (IdLifetime.SHOT, 0x12345678), (IdLifetime.STABLE, 261))
    ]
