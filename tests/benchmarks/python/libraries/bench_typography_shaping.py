"""HarfBuzz shaping, bidi analysis, font parsing and warmed contour extraction."""

from collections.abc import Callable, Sequence
import math

from bidi import get_display
from icu import Bidi, UnicodeString
import msgspec
import pytest
from uharfbuzz import Buffer, Face, Font, shape

from rasm.testing.bench import BenchmarkFixture, digest_bytes, fixture_cache_filter, memory_footprint, memory_footprint_budget
from rasm.testing.fonts import probe_font
from rasm_typography import Binary, Shaped, TextNaskh

# --- [CONSTANTS] ------------------------------------------------------------------------

_SCRIPT = TextNaskh().script
_REQUIRED = (_SCRIPT.stem, _SCRIPT.head, _SCRIPT.teeth, _SCRIPT.dotted)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _texts(count: int, *, rtl_marked: bool) -> tuple[str, ...]:
    """Builds `count` deterministic text runs for HarfBuzz shaping benchmarks."""
    base_words = ("Hx", "xH", "HH", "x", "HxH")
    marked_words = (
        "\u0628\u064e\u0627\u0631\u064e\u0627\u0646\u0650",
        "\u0633\u064e\u0644\u0627\u0645\u064f",
        "\u0642\u064e\u0644\u064e\u0645\u0650",
        "\u0646\u064f\u0648\u0631\u0653",
        "\u0633\u064e\u0627\u06cc\u0651\u064e\u0647",
    )
    pool = marked_words if rtl_marked else base_words
    return tuple(" ".join(pool[(index + slot) % len(pool)] for slot in range(6 if rtl_marked else 2)) for index in range(count))


def _reference(data: bytes, /) -> Callable[[str, str], tuple[tuple[str, int, float], ...]]:
    font = Font(Face(data))

    def shaped(text: str, direction: str, /) -> tuple[tuple[str, int, float], ...]:
        buffer = Buffer()
        buffer.add_utf8(text.encode())
        buffer.direction = direction
        buffer.guess_segment_properties()
        buffer.language = "fa" if direction == "rtl" else "en"
        shape(font, buffer, shapers=["ot"])
        return msgspec.convert(
            tuple((font.glyph_to_string(info.codepoint), info.cluster, position.x_advance) for info, position in zip(buffer.glyph_infos, buffer.glyph_positions, strict=True)),
            type=tuple[tuple[str, int, float], ...],
        )

    return shaped


def _positions(shaped: Shaped, /) -> tuple[tuple[str, int, float], ...]:
    return tuple((item.glyph, item.cluster, item.advance) for item in shaped.placed)


def _verify(benchmark: BenchmarkFixture, shaped: Sequence[Shaped], /) -> None:
    assert shaped
    assert all(item.placed and item.width > 0 for item in shaped)
    assert all(glyph.glyph != ".notdef" for item in shaped for glyph in item.placed)
    benchmark.extra_info["digest"] = digest_bytes(msgspec.json.encode(tuple(map(_positions, shaped))))


@pytest.mark.parametrize("run_count,rtl_marked", [pytest.param(20, False, id="easy-20-ascii"), pytest.param(400, True, id="hard-400-marked-rtl")])
def test_bench_typography_shaping_runs(benchmark: BenchmarkFixture, run_count: int, *, rtl_marked: bool) -> None:
    """Measures shaping short ASCII runs and long diacritic-heavy Perso-Arabic runs."""
    data, _, _ = probe_font(22, with_features=True, required=_REQUIRED)
    binary = Binary(data=data)
    texts = _texts(run_count, rtl_marked=rtl_marked)
    direction = "rtl" if rtl_marked else "ltr"
    language = "fa" if rtl_marked else "en"
    binary.shaped(texts[0], language=language, direction=direction)

    shaped = benchmark(lambda: tuple(binary.shaped(text, language=language, direction=direction) for text in texts))
    reference = _reference(data)
    assert tuple(map(_positions, shaped)) == tuple(reference(text, direction) for text in texts)
    _verify(benchmark, shaped)


def _mixed_runs() -> Callable[[str], tuple[tuple[str, int], ...]]:
    bidi = Bidi()

    def runs(text: str, /) -> tuple[tuple[str, int], ...]:
        bidi.setPara(UnicodeString(text), 0)
        return tuple(
            (text[start : start + length], direction)
            for index in range(msgspec.convert(bidi.countRuns(), int))
            for start, length, direction in (msgspec.convert(bidi.getVisualRun(index), tuple[int, int, int]),)
        )

    return runs


@pytest.mark.parametrize("run_count", [pytest.param(20, id="easy-20"), pytest.param(400, id="hard-400")])
def test_bench_typography_icu_mixed_direction_shaping(benchmark: BenchmarkFixture, run_count: int) -> None:
    """Measures ICU visual-run segmentation plus production shaping of each logical run."""
    data, _, _ = probe_font(22, with_features=True, required=_REQUIRED)
    binary = Binary(data=data)
    texts = tuple(f"Hx {text} xH" for text in _texts(run_count, rtl_marked=True))
    segmented = _mixed_runs()
    binary.shaped("Hx", language="en", direction="ltr")

    def run() -> tuple[tuple[Shaped, ...], ...]:
        return tuple(tuple(binary.shaped(part, language="fa" if direction else "en", direction="rtl" if direction else "ltr") for part, direction in segmented(text)) for text in texts)

    shaped = benchmark(run)
    assert len(shaped) == run_count
    reference = _reference(data)
    for text, parts in zip(texts, shaped, strict=True):
        runs = segmented(text)
        assert tuple(part.text for part in parts) == tuple(part for part, _ in runs)
        assert tuple(map(_positions, parts)) == tuple(reference(part, "rtl" if direction else "ltr") for part, direction in runs)
    _verify(benchmark, tuple(part for word in shaped for part in word))


@pytest.mark.parametrize("run_count", [pytest.param(20, id="easy-20"), pytest.param(400, id="hard-400")])
def test_bench_typography_python_bidi_visual_order(benchmark: BenchmarkFixture, run_count: int) -> None:
    """Measures independent Python bidi visual ordering of mixed-direction text."""
    words = ("باران", "سلام", "قلم", "نور", "سایه")
    texts = tuple(f"Hx {words[index % len(words)]} xH" for index in range(run_count))

    ordered = benchmark(lambda: tuple(get_display(text, base_dir="L") for text in texts))
    assert ordered == tuple(f"Hx {words[index % len(words)][::-1]} xH" for index in range(run_count))
    benchmark.extra_info["digest"] = digest_bytes(msgspec.json.encode(ordered))


@pytest.mark.parametrize("letter_count,with_features", [pytest.param(6, False, id="easy-6-bare"), pytest.param(22, True, id="hard-22-full-perso-arabic")])
def test_bench_typography_binary_cold_parse(benchmark: BenchmarkFixture, letter_count: int, *, with_features: bool) -> None:
    """Measures cold font decoding including native face and fontTools table parsing."""
    data, _, _ = probe_font(letter_count, with_features=with_features, required=_REQUIRED)

    def run() -> Binary:
        binary = Binary(data=data)
        binary.tables.ensureDecompiled()
        _ = binary.order
        return binary

    parsed = benchmark(run)
    assert parsed.upem == 1000
    assert parsed.order == tuple(parsed.tables.getGlyphOrder())
    assert len(parsed.encoded) == letter_count + 9
    benchmark.extra_info["digest"] = digest_bytes(msgspec.json.encode(parsed.order))


@pytest.mark.parametrize("letter_count,with_features", [pytest.param(6, False, id="easy-6-bare"), pytest.param(22, True, id="hard-22-full-perso-arabic")])
def test_bench_typography_binary_pieces(benchmark: BenchmarkFixture, letter_count: int, *, with_features: bool) -> None:
    """Measures piece extraction on an already opened binary with no precomputed pieces."""
    data, _, _ = probe_font(letter_count, with_features=with_features, required=_REQUIRED)
    expected = Binary(data=data)
    glyph_names = tuple(name for name in expected.order if name not in {".notdef", "space"})

    def setup() -> tuple[tuple[Binary], dict[str, object]]:
        binary = Binary(data=data)
        _ = binary.order
        return (binary,), {}

    extracted = benchmark.pedantic(lambda binary: tuple(binary.pieces(name) for name in glyph_names), setup=setup, rounds=5, warmup_rounds=1)
    assert extracted == tuple(expected.pieces(name) for name in glyph_names)
    assert len(extracted) == len(glyph_names)
    assert all(group and all(math.isfinite(part[0]) and part[0] > 0 for part in group) for group in extracted)
    benchmark.extra_info["digest"] = digest_bytes(msgspec.json.encode(extracted))


# --- [MEMORY_GATES] ---------------------------------------------------------------------


@pytest.fixture
def shaping_batch() -> tuple[Binary, tuple[Shaped, ...]]:
    """Warms the native font and text corpus before the native-memory trace begins."""
    memory_footprint()
    data, _, _ = probe_font(22, with_features=True, required=_REQUIRED)
    binary = Binary(data=data)
    expected = tuple(binary.shaped(text, language="fa", direction="rtl") for text in _texts(100, rtl_marked=True))
    return binary, expected


@pytest.mark.parametrize(
    "budget",
    [
        pytest.param(8 * 1024**2, id="peak", marks=pytest.mark.limit_memory("8 MB")),
        pytest.param(8 * 1024**2, id="leaks", marks=pytest.mark.limit_leaks("0 B", filter_fn=fixture_cache_filter(memory_footprint))),
    ],
)
def test_mem_shaping_bounded_and_leak_free(shaping_batch: tuple[Binary, tuple[Shaped, ...]], budget: int) -> None:
    """50 repeated shaping batches preserve complete cluster and glyph placement records."""
    binary, expected = shaping_batch
    with memory_footprint_budget(budget):
        for _ in range(50):
            assert tuple(binary.shaped(item.text, language="fa", direction="rtl") for item in expected) == expected
