"""Text Naskh and Persian probe faces, contextual forms, lam-alef ligature, and shaping corpora for the typography benchmarks."""

from functools import partial

import msgspec
import pytest

from rasm.records.stores import RecordFile
from rasm.testing.fonts import probe_font
from rasm.testing.outcomes import settled
from rasm.typography.builds import constructed, Construction
from rasm.typography.faces.declaration import Face, TextNaskh
from rasm.typography.faces.joining import Joining, Joinings
from rasm.typography.shaping.corpus import Corpus
from rasm.typography.shaping.runs import Binary, Shaped

# --- [CONSTANTS] ------------------------------------------------------------------------

_WORDS = ("کتاب", "باران", "معلم", "تابلو", "جهان", "سلام", "نگاه", "پیچید")

# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="session")
def face() -> Face:
    """Returns the Persian Naskh record whose script requires the probe letters."""
    return Face(family="BenchProbe", style="Regular", genre=TextNaskh())


@pytest.fixture(scope="session")
def naskh(pytestconfig: pytest.Config) -> tuple[Binary, Corpus]:
    """Open Bawwab Regular and the Perso-Arabic shaping corpus once per session."""
    folder = pytestconfig.rootpath / "assets/fonts/perso-arabic"
    return Binary(data=(folder / "naskh/Bawwab/Bawwab-Regular.ttf").read_bytes()), settled(RecordFile(path=folder / "corpus.toml", decoder=msgspec.json.Decoder(Corpus)).read())


@pytest.fixture(scope="session")
def naskh_runs(naskh: tuple[Binary, Corpus]) -> tuple[Shaped, ...]:
    """Shape each Persian corpus line before outline workloads start."""
    binary, corpus = naskh
    return tuple(map(partial(binary.shaped, language="fa"), corpus.lines))


@pytest.fixture(scope="session")
def probe(face: Face) -> tuple[bytes, Joinings, Corpus]:
    """Returns the probe font of the script's required letters and every other the probe draws, the joining row of each, and the Persian corpus spelled in those letters alone."""
    script = face.genre.script
    data, joinings, codes = probe_font(22, with_features=True, required=(script.stem, script.head, script.teeth, script.dotted))
    prose = (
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
    marked = ("کِتَابِ مَن", "مُعَلِّمِ پِدَر", "قَلَمِ سَلَام", "بَارَانِ بَهَار", "نُورِ جَهَان", "عُمرِ گُل")
    corpus = Corpus(
        prose=frozendict(fa=prose),
        marked=marked,
        annotated=(),
        deep=(),
        words=_WORDS,
        digits=(),
        punctuation=(),
        joins=_WORDS,
        seam=("نیکی", "بیمه"),
        zwnj=tuple(
            f"{head}\N{ZERO WIDTH NON-JOINER}{tail}"
            for head, tail in (("کتاب", "\N{ARABIC LETTER HEH}\N{ARABIC LETTER ALEF}"), ("نامه", "ای"), ("م\N{ARABIC LETTER FARSI YEH}", "رو\N{ARABIC LETTER FARSI YEH}م"))
        ),
        ligatures=("سلام",),
        letters=codes,
        vowel_stacks=("\N{ARABIC FATHA}", "\N{ARABIC DAMMA}", "\N{ARABIC KASRA}"),
        stacks=("\N{ARABIC SHADDA}\N{ARABIC FATHA}", "\N{ARABIC SHADDA}\N{ARABIC KASRA}"),
    )
    return data, frozendict({code: (Joining(kind), group) for code, (kind, group) in joinings.items()}), corpus


@pytest.fixture(scope="session")
def built(face: Face, probe: tuple[bytes, Joinings, Corpus]) -> Construction:
    """Returns the probe face constructed through every rule of its plan, the build the metrics, construction, and requirement cases read."""
    data, joinings, corpus = probe
    return settled(constructed(Binary(data=data), face, corpus, joinings=joinings))
