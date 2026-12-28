"""Text Naskh and Persian probe faces, contextual forms, lam-alef ligature, and shaping corpora for the typography benchmarks."""

import pytest

from rasm.testing.fonts import probe_font
from rasm.testing.outcomes import settled
from rasm.typography.builds import Build, built
from rasm.typography.compiled import CompiledFont, GlyphRun
from rasm.typography.corpora import Corpus
from rasm.typography.faces import Face
from rasm.typography.scripts.languages import Coverage

# --- [VALUES] ---------------------------------------------------------------------------

_WORDS = ("کتاب", "باران", "معلم", "تابلو", "جهان", "سلام", "نگاه", "پیچید")

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="session")
def face() -> Face:
    """Returns the Persian Naskh record whose script requires the probe letters."""
    return Face(family="BenchProbe", style="Regular")


@pytest.fixture(scope="session")
def naskh(pytestconfig: pytest.Config) -> CompiledFont:
    """Bawwab Regular, the real Text Naskh original for shaping and geometry."""
    return CompiledFont(data=(pytestconfig.rootpath / "assets/fonts/perso-arabic/naskh/Bawwab/Bawwab-Regular.ttf").read_bytes())


@pytest.fixture(scope="session")
def naskh_texts() -> tuple[tuple[str, str], ...]:
    """Every line of the Persian and Arabic texts with the language it is written in."""
    return tuple((text, language.tag) for language in Coverage().languages for text in language.corpus.lines)


@pytest.fixture(scope="session")
def naskh_runs(naskh: CompiledFont, naskh_texts: tuple[tuple[str, str], ...]) -> tuple[GlyphRun, ...]:
    """Shape the corpus before outline workloads start."""
    return tuple(naskh.shaped(text, language=language) for text, language in naskh_texts)


@pytest.fixture(scope="session")
def probe(face: Face) -> tuple[bytes, Corpus]:
    """Returns the probe font of the script's required letters and every other the probe draws, and the Persian corpus spelled in those letters alone."""
    script = face.script
    data, _, codes = probe_font(22, with_features=True, required=(script.stem, script.head, script.teeth, script.dotted))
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
        words=_WORDS,
        kashidas=_WORDS,
        joins=("نیکی", "بیمه"),
        zwnj=("کتاب\N{ZERO WIDTH NON-JOINER}\N{ARABIC LETTER HEH}\N{ARABIC LETTER ALEF}", "نامه\N{ZERO WIDTH NON-JOINER}ای", "می\N{ZERO WIDTH NON-JOINER}رویم"),
        ligatures=("سلام",),
        letters=codes,
        vowels=("\N{ARABIC FATHA}", "\N{ARABIC DAMMA}", "\N{ARABIC KASRA}"),
        mark_stacks=("\N{ARABIC SHADDA}\N{ARABIC FATHA}", "\N{ARABIC SHADDA}\N{ARABIC KASRA}"),
    )
    return data, corpus


@pytest.fixture(scope="session")
def build(face: Face, probe: tuple[bytes, Corpus]) -> Build:
    """Probe face built through every step."""
    data, corpus = probe
    return settled(built(CompiledFont(data=data), face, corpus=corpus))
