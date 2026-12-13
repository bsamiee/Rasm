"""Faces the typography benchmarks shape, draw, rebuild, and verify: a Text Naskh original of the declared font set with the set's shaping corpus, and a probe font of every letter the probe draws with its contextual forms and lam-alef ligature, the Persian corpus spelled in those letters, and the face constructed from it."""

from collections.abc import Generator

from expression import Ok
import msgspec
import pytest

from rasm.records import RecordFile
from rasm.testing import settled
from rasm.testing.fonts import probe_font
from rasm.typography.builds import constructed, Construction
from rasm.typography.faces.declaration import Face, TextNaskh
from rasm.typography.faces.glyphs import Joining, Joinings
from rasm.typography.shaping.corpus import Corpus
from rasm.typography.shaping.runs import Binary

# --- [CONSTANTS] ------------------------------------------------------------------------

_PROSE = (
    "این کتاب را برای دوستم فرستادم",
    "مردم در کوچه باران را دیدند",
    "معلم با قلم روی تابلو درس داد",
    "پدر و مادر به دیدن ما رسیدند",
    "دل من برای کوه و دریا تنگ است",
    "جهان پر رنگ و نور است",
    "عمر گل کوتاه است",
    "قلب ما با یک نگاه گرم بود",
    "صدای باران در کوچه پیچید",
    "سلام ما را به معلم برسان",
    "فردا با پدر به سفر می\N{ZERO WIDTH NON-JOINER}رویم",
)
_MARKED = ("کِتَابِ مَن", "مُعَلِّمِ پِدَر", "قَلَمِ سَلَام", "بَارَانِ بَهَار", "نُورِ جَهَان", "عُمرِ گُل")
_WORDS = ("کتاب", "باران", "معلم", "تابلو", "جهان", "سلام", "نگاه", "پیچید")

# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="session")
def face() -> Face:
    """Returns the Persian Naskh record whose script requires the probe letters."""
    return Face(family="BenchProbe", style="Regular", genre=TextNaskh())


@pytest.fixture(scope="session")
def naskh(pytestconfig: pytest.Config) -> tuple[bytes, Corpus]:
    """Returns the original of the first Text Naskh face the `assets` submodule's font set declares, with the set's shaping corpus, the curves, marks, joins, and text shaping and outline cases read."""
    folder = pytestconfig.rootpath / "assets/fonts/perso-arabic"
    return (folder / "naskh/Bawwab/Bawwab-Regular.ttf").read_bytes(), settled(RecordFile(path=folder / "corpus.toml", decoder=msgspec.json.Decoder(Corpus)).read())


@pytest.fixture(scope="session")
def probe(face: Face) -> tuple[bytes, Joinings, Corpus]:
    """Returns the probe font of the script's required letters and every other the probe draws, the joining row of each, and the Persian corpus spelled in those letters alone."""
    script = face.genre.script
    data, joinings, codes = probe_font(22, with_features=True, required=(script.stem, script.head, script.teeth, script.dotted))
    corpus = Corpus(
        prose=frozendict(fa=_PROSE),
        marked=_MARKED,
        annotated=(),
        deep=(),
        words=_WORDS,
        digits=(),
        punctuation=(),
        joins=_WORDS,
        seam=("نیکی", "بیمه"),
        zwnj=tuple(f"{head}\N{ZERO WIDTH NON-JOINER}{tail}" for head, tail in (("کتاب", "ها"), ("نامه", "ای"), ("می", "رویم"))),
        ligatures=("سلام",),
        letters=codes,
        vowel_stacks=("\N{ARABIC FATHA}", "\N{ARABIC DAMMA}", "\N{ARABIC KASRA}"),
        stacks=("\N{ARABIC SHADDA}\N{ARABIC FATHA}", "\N{ARABIC SHADDA}\N{ARABIC KASRA}"),
    )
    return data, frozendict({code: (Joining(kind), group) for code, (kind, group) in joinings.items()}), corpus


@pytest.fixture(scope="session", autouse=True)
def fetched(probe: tuple[bytes, Joinings, Corpus]) -> Generator[None]:
    """Answers construction's read of the pinned Unicode joining table with the probe's joining rows, as benchmarks run without network."""
    with pytest.MonkeyPatch.context() as patch:
        patch.setattr("rasm.typography.builds.fetched", lambda _cache: Ok(probe[1]))
        yield


@pytest.fixture(scope="session")
def built(face: Face, probe: tuple[bytes, Joinings, Corpus], tmp_path_factory: pytest.TempPathFactory) -> Construction:
    """Returns the probe face constructed through every rule of its plan, the build the metrics, construction, and requirement cases read."""
    data, _, corpus = probe
    return settled(constructed(Binary(data=data), face, corpus, cache=tmp_path_factory.mktemp("unicode")))
