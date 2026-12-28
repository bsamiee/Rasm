"""Text Naskh and Persian probe faces, contextual forms, lam-alef ligature, and shaping corpora for the font benchmarks."""

import pytest

from rasm.fonts.builds import Build, built
from rasm.fonts.corpora import Corpus
from rasm.fonts.faces import Face
from rasm.fonts.opentype import GlyphRun, OpenTypeFont
from rasm.fonts.scripts.languages import Coverage, Script
from rasm.testing.fonts import probe_font
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

_WORDS = ("کتاب", "باران", "معلم", "تابلو", "جهان", "سلام", "نگاه", "پیچید")

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="session")
def naskh(pytestconfig: pytest.Config) -> OpenTypeFont:
    """Bawwab Regular, the real Text Naskh original for shaping and geometry."""
    return OpenTypeFont(data=(pytestconfig.rootpath / "assets/fonts/perso-arabic/naskh/Bawwab/Bawwab-Regular.ttf").read_bytes())


@pytest.fixture(scope="session")
def naskh_texts() -> tuple[tuple[str, str], ...]:
    """Every line of the Persian and Arabic texts with the language it is written in."""
    return tuple((text, language.tag) for language in Coverage().languages for text in language.corpus.lines)


@pytest.fixture(scope="session")
def naskh_runs(naskh: OpenTypeFont, naskh_texts: tuple[tuple[str, str], ...]) -> tuple[GlyphRun, ...]:
    """Shape the corpus before outline workloads start."""
    return tuple(naskh.shaped(text, language=language) for text, language in naskh_texts)


@pytest.fixture(scope="session")
def probe() -> tuple[OpenTypeFont, Face]:
    """Returns the probe font of the script's required letters and every other the probe draws, and a text Naskh face measured on Persian texts spelled in those letters alone."""
    script = Script()
    data, codes = probe_font(22, required=(script.stem, script.head, script.teeth, script.dotted))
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
    texts = Corpus(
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
    return OpenTypeFont(data=data), Face(family="BenchProbe", style="Regular", coverage=Coverage(texts=texts))


@pytest.fixture(scope="session")
def build(probe: tuple[OpenTypeFont, Face]) -> Build:
    """Probe face built through every step."""
    return settled(built(*probe))
