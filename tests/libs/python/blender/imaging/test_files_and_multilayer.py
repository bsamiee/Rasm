"""Image IO, storage/DWA headroom, layered TIFF documents, Linear Raw DNGs, multilayer EXRs, and Cryptomatte."""

import pathlib

from expression import Error, NOTHING, Ok, Some
import numpy as np
import OpenImageIO
import psdtags
import PyOpenColorIO
import pytest
import tifffile

from rasm_imaging import (
    basis,
    Codec,
    Coding,
    Deflate,
    Depth,
    Document,
    Format,
    ImageFile,
    images,
    LayerGroup,
    LinearRaw,
    Matte,
    Multilayer,
    Optics,
    Pass,
    PassLayout,
    PassRole,
    PixelLayer,
    Plain,
    read_codes,
    read_file,
    REC709_SCENE,
    Storage,
)
from rasm_records import Fault, Reason
from rasm_testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [STORAGE_AND_FORMATS]


def test_dwa_margin_piecewise_seam_at_50_and_storage_headroom_clipping() -> None:
    """Dwa.margin follows the exact piecewise formula across level 50 and Storage clips HALF by margin."""
    assert images.Dwa(level=0).margin == 2048
    assert images.Dwa(level=45).margin == 2048 + 32 * 45
    assert images.Dwa(level=50).margin == 2048 + 32 * 50
    assert images.Dwa(level=51).margin == 3624 + 128 * 1
    assert images.Dwa(level=100).margin == 3624 + 128 * 50

    extreme = np.array([[[-1e5, 0.5, 1e5, 1.0]]], dtype=np.float32)
    half_plain = settled(Storage(depth=Depth.HALF).stored(extreme))
    np.testing.assert_array_equal(half_plain, [[[-65504.0, 0.5, 65504.0, 1.0]]])

    dwa50 = images.Dwa(level=50)
    half_dwa = settled(Storage(depth=Depth.HALF, compression=Some(dwa50)).stored(extreme))
    bound = 65504.0 - dwa50.margin
    np.testing.assert_array_equal(half_dwa, [[[-bound, 0.5, bound, 1.0]]])

    assert settled(Storage(depth=Depth.FLOAT).stored(extreme)) is extreme


def test_format_resolution_depth_validation_and_compressions(tmp_path: pathlib.Path) -> None:
    """Format resolves writable suffixes, refuses unsupported extensions and depths, and lists valid codecs."""
    png = settled(Format.of(tmp_path / "shot.png"))
    exr = settled(Format.of(tmp_path / "shot.exr"))
    assert png.name == "png"
    assert exr.name == "openexr"
    assert settled(png.stored(Depth.UINT8)) is Depth.UINT8
    assert settled(exr.stored(Depth.HALF)) is Depth.HALF
    assert any(isinstance(c, Deflate) for c in png.compressions)
    assert any(isinstance(c, images.Dwa) for c in exr.compressions)

    match png.stored(Depth.FLOAT):
        case Error((Fault(reason=Reason.OUTSIDE),)):
            pass
        case other:
            pytest.fail(f"Expected OUTSIDE fault for float PNG, got {other!r}")

    match Format.of(tmp_path / "shot.not_a_real_format"):
        case Error((Fault(reason=Reason.OUTSIDE),)):
            pass
        case other:
            pytest.fail(f"Expected OUTSIDE fault for unknown extension, got {other!r}")


# --- [IMAGE_FILE_IO]


def test_image_file_roundtrips_png_and_exr_with_tags_untagged_fallback_channels_and_codes(tmp_path: pathlib.Path) -> None:
    """ImageFile writes CICP/colorInteropID tags, falls back via UNTAGGED roles, slices channels, and reads native codes."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    plane = np.array(
        [
            [[0.2, 0.4, 0.6, 1.0], [0.5, 0.25, 0.125, 0.5]],
            [[0.8, 0.2, 0.1, 0.0], [1.0, 0.5, 0.0, 1.0]],
        ],
        dtype=np.float32,
    )

    png_path = tmp_path / "display.png"
    display_img = ImageFile(pixels=plane, colorspace="sRGB - Display")
    settled(display_img.written(png_path, Storage(depth=Depth.UINT8, coding=Coding.ROUNDED), {"Artist": "Rasm"}, config))

    reloaded_png = settled(read_file(png_path, config))
    assert reloaded_png.colorspace == "sRGB Encoded Rec.709 (sRGB)"
    assert reloaded_png.header.get_string_attribute("Artist") == "Rasm"
    assert tuple(reloaded_png.header.getattribute("CICP")) == (1, 13, 0, 1)

    empty_ch = settled(read_file(png_path, config, channels=Some(())))
    assert empty_ch.pixels.shape == (2, 2, 0)
    swapped = settled(read_file(png_path, config, channels=Some((2, 0))))
    assert swapped.pixels.shape == (2, 2, 2)
    np.testing.assert_allclose(swapped.pixels[0, 0], [0.6, 0.2], atol=1.0 / 255.0)

    (codes,) = settled(read_codes(png_path)).to_list()
    assert codes.dtype == np.uint8
    np.testing.assert_array_equal(codes[1, 0], [204, 51, 26, 0])

    exr_path = tmp_path / "scene.exr"
    hdr_plane = np.full((3, 5, 3), (2.5, 0.18, 0.05), dtype=np.float32)
    settled(ImageFile(pixels=hdr_plane, colorspace=REC709_SCENE).written(exr_path, Storage(depth=Depth.FLOAT, compression=Some(Deflate())), {}, config))
    reloaded_exr = settled(read_file(exr_path, config))
    assert reloaded_exr.header.get_string_attribute("colorInteropID")
    np.testing.assert_allclose(reloaded_exr.pixels, hdr_plane, atol=1e-6)
    assert settled(read_codes(exr_path)) is NOTHING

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


def test_jpeg_generations_degrades_repeatedly_and_zero_count_is_identity() -> None:
    """Zero JPEG generations returns input unchanged; repeated low-quality cycles preserve shape and introduce loss."""
    rng = np.random.default_rng(12)
    rgb = rng.integers(0, 256, size=(16, 16, 3), dtype=np.uint8)
    np.testing.assert_array_equal(settled(images.generations(rgb, quality=80, subsampling="4:4:4", count=0)), rgb)
    degraded = settled(images.generations(rgb, quality=15, subsampling="4:2:0", count=4))
    assert degraded.shape == rgb.shape
    assert degraded.dtype == np.uint8
    assert not np.array_equal(degraded, rgb)


# --- [DOCUMENTS_AND_DNG]


def test_document_writes_layered_tiff_with_masks_groups_and_unicode_names(tmp_path: pathlib.Path) -> None:
    """Layered TIFF round-trips composite, mask channel, nested group dividers, and Unicode layer names via psdtags."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    h, w = 4, 6
    color = np.full((h, w, 3), 200, dtype=np.uint8)
    alpha = np.full((h, w), 255, dtype=np.uint8)
    mask = np.full((h, w), 128, dtype=np.uint8)
    composite = np.concatenate((color, alpha[..., None]), axis=-1)

    doc = Document(
        layers=(
            PixelLayer(name="Base", color=color, alpha=alpha),
            LayerGroup(name="グループ", layers=(PixelLayer(name="Masked_層", color=color // 2, alpha=alpha, mask=Some(mask), opacity=0.5, visible=False),)),
        ),
        composite=composite,
        colorspace="sRGB - Display",
        density=72.0 / 0.0254,
    )
    out = tmp_path / "layered.tif"
    assert settled(doc.written(out, config)) == out

    with tifffile.TiffFile(out) as tif:
        page = tif.pages[0]
        np.testing.assert_array_equal(page.asarray(), composite)
        source_tag = page.tags["ImageSourceData"].value
        parsed = psdtags.TiffImageSourceData.frombytes(source_tag)
        unicode_names = [next(item.value for item in layer.info if isinstance(item, psdtags.PsdString)) for layer in parsed.layers.layers]
        assert unicode_names == ["Base", "</Layer group>", "Masked_層", "グループ"]
        masked_layer = parsed.layers.layers[2]
        assert any(ch.channelid == psdtags.PsdChannelId.USER_LAYER_MASK for ch in masked_layer.channels)


def test_linear_raw_writes_dng_tags_and_refuses_singular_basis(tmp_path: pathlib.Path) -> None:
    """LinearRaw DNG writes DNGVersion, inverted ColorMatrix1, exposure, and optics tags, and refuses singular bases."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    rec_basis = settled(basis(config, REC709_SCENE))
    frame = np.full((4, 6, 3), 0.18, dtype=np.float32)
    raw = LinearRaw(make="Rasm", model="VirtualCam", exposure=1.5, optics=Some(Optics(focal_length=0.05, f_number=2.8)))
    dng_path = tmp_path / "frame.dng"
    assert settled(raw.written(dng_path, frame, rec_basis)) == dng_path

    with tifffile.TiffFile(dng_path) as tif:
        tags = tif.pages[0].tags
        assert tags["Make"].value == "Rasm"
        assert tags["Model"].value == "VirtualCam"
        assert tuple(tags["DNGVersion"].value) == (1, 4, 0, 0)
        cm = np.array([num / den for num, den in zip(tags["ColorMatrix1"].value[0::2], tags["ColorMatrix1"].value[1::2])]).reshape(3, 3)
        np.testing.assert_allclose(cm, np.linalg.inv(rec_basis), atol=1e-5)
        exp_num, exp_den = tags["BaselineExposure"].value
        assert exp_num / exp_den == pytest.approx(1.5, abs=1e-5)
        fl_num, fl_den = tags["FocalLength"].value
        assert fl_num / fl_den == pytest.approx(50.0, abs=1e-4)

    match raw.written(tmp_path / "singular.dng", frame, np.zeros((3, 3), dtype=np.float64)):
        case Error((Fault(reason=Reason.FAILED),)):
            pass
        case other:
            pytest.fail(f"Expected FAILED fault for singular DNG basis, got {other!r}")


# --- [MULTILAYER_AND_CRYPTOMATTE]


@pytest.mark.parametrize("layout", [PassLayout.PARTS, PassLayout.INTERLEAVED])
def test_multilayer_forces_lossless_deflate_on_data_passes_and_supports_picked_fingerprint_and_rewritten(tmp_path: pathlib.Path, layout: PassLayout) -> None:
    """Lossy DWA storage upgrades any part holding PassRole.DATA to lossless Deflate FLOAT while preserving beauty."""
    beauty = Pass(layer="Beauty", channels=("R", "G", "B"), role=PassRole.COLOR)
    depth = Pass(layer="Depth", channels=("Z",), role=PassRole.DATA)
    beauty_pixels = np.full((6, 8, 3), (0.5, 0.25, 0.125), dtype=np.float32)
    depth_pixels = np.linspace(1.0, 48.0, 48, dtype=np.float32).reshape(6, 8, 1)
    planes = {beauty: beauty_pixels, depth: depth_pixels}

    path = tmp_path / f"multi_{layout.name.lower()}.exr"
    storage = Storage(depth=Depth.HALF, compression=Some(images.Dwa(level=45)))
    settled(Multilayer.written(path, (beauty, depth), layout, storage, (8, 6), {"volatile": "v1", "stable": "keep"}, lambda p: Ok(planes[p])))

    multi = settled(Multilayer.read(path))
    if layout is PassLayout.PARTS:
        assert multi.parts[0].get_string_attribute("compression").startswith("dwaa")
        assert multi.parts[1].get_string_attribute("compression").startswith("zip")
    else:
        assert multi.parts[0].get_string_attribute("compression").startswith("zip")

    recovered_z = settled(multi.picked(("Missing", "Depth"), ("Z",)))
    np.testing.assert_array_equal(recovered_z, depth_pixels)

    match multi.picked(("NoA", "NoB"), ("R",)):
        case Error((Fault(reason=Reason.ABSENT),)):
            pass
        case other:
            pytest.fail(f"Expected ABSENT fault for missing layer, got {other!r}")

    fp1 = settled(multi.fingerprint(include=lambda k: k != "volatile"))
    fp2 = settled(multi.fingerprint(include=lambda k: k != "volatile"))
    assert fp1 == fp2

    mtime_before = path.stat().st_mtime_ns
    settled(Multilayer.rewritten(path, NOTHING, lambda names: names))
    assert path.stat().st_mtime_ns == mtime_before

    settled(Multilayer.rewritten(path, Some(OpenImageIO.ROI(1, 7, 1, 5)), lambda names: tuple(n.replace("Beauty.", "Main.") for n in names)))
    rewritten = settled(Multilayer.read(path))
    assert any(layer.name == "Main" for layer in rewritten.layers)
    assert rewritten.parts[0].full_width == 6
    assert rewritten.parts[0].full_height == 4


def test_cryptomatte_clamps_exponents_partitions_views_computes_coverage_and_refuses_bad_manifests(tmp_path: pathlib.Path) -> None:
    """Cryptomatte clamps exponents to [1, 254], splits per-part views, measures areas/fills, and refuses invalid inputs."""
    zero_exp_hex = "00123456"
    max_exp_hex = "ff654321"
    clamped_zero = (0x00123456 & 0x807FFFFF) | (1 << 23)
    clamped_max = (0xFF654321 & 0x807FFFFF) | (254 << 23)
    manifest = f'{{"floor": "{zero_exp_hex}", "hero": "{max_exp_hex}"}}'

    def rank_plane(id_bits: int, cov: float) -> np.ndarray:
        buf = np.zeros((2, 2, 4), dtype=np.float32)
        buf.view(np.uint32)[0, 0, 0] = id_bits
        buf[0, 0, 1] = cov
        return buf

    crypto_path = tmp_path / "crypto.exr"
    out = OpenImageIO.ImageOutput.create(str(crypto_path))
    assert out is not None
    specs = []
    for view_name in ("left", "right"):
        spec = OpenImageIO.ImageSpec(2, 2, 4, OpenImageIO.FLOAT)
        spec.channelnames = ("CryptoObject00.R", "CryptoObject00.G", "CryptoObject00.B", "CryptoObject00.A")
        spec.attribute("name", f"CryptoObject00_{view_name}")
        spec.attribute("view", view_name)
        spec.attribute("cryptomatte/abc1234/name", "CryptoObject")
        spec.attribute("cryptomatte/abc1234/manifest", manifest)
        specs.append(spec)
    assert out.open(str(crypto_path), specs)
    assert out.write_image(rank_plane(clamped_zero, 0.75))
    assert out.open(str(crypto_path), specs[1], "AppendSubimage")
    assert out.write_image(rank_plane(clamped_max, 0.5))
    assert out.close()

    multi = settled(Multilayer.read(crypto_path))
    mattes = settled(Matte.found(multi, header=multi.parts[0]))
    assert len(mattes) == 2
    assert {m.view for m in mattes} == {Some("left"), Some("right")}
    left_matte = next(m for m in mattes if m.view == Some("left"))
    assert left_matte.ids["floor"] == clamped_zero
    assert left_matte.ids["hero"] == clamped_max

    cov = settled(left_matte.coverage(frozenset({"floor", "unknown"})))
    assert cov[0, 0] == pytest.approx(0.75)
    assert cov[1, 1] == 0.0
    areas = settled(left_matte.areas())
    assert areas["floor"] == pytest.approx(0.75 / 4.0)
    assert areas["hero"] == 0.0
    filled = settled(left_matte.filled(frozenset({"floor"}), np.array([1.0, 0.5, 0.25])))
    np.testing.assert_allclose(filled[0, 0], [0.75, 0.375, 0.1875, 0.75], atol=1e-6)

    bad_header = OpenImageIO.ImageSpec(multi.parts[0])
    bad_header.attribute("cryptomatte/abc1234/manifest", '{"bad": "not8hex!"}')
    match Matte.found(multi, header=bad_header):
        case Error((Fault(reason=Reason.UNREADABLE),)):
            pass
        case other:
            pytest.fail(f"Expected UNREADABLE fault for bad manifest, got {other!r}")

    mv_spec = OpenImageIO.ImageSpec(multi.parts[0])
    mv_spec.attribute("multiView", OpenImageIO.TypeDesc("string[2]"), ["left", "right"])
    mv_multi = Multilayer(path=crypto_path, parts={0: mv_spec})
    match Matte.found(mv_multi, header=multi.parts[0]):
        case Error((Fault(reason=Reason.OUTSIDE),)):
            pass
        case other:
            pytest.fail(f"Expected OUTSIDE fault for single-part multiView, got {other!r}")

    assert Plain(codec=Codec.PIZ).lossy is False
    assert Plain(codec=Codec.PXR24).lossy is True
