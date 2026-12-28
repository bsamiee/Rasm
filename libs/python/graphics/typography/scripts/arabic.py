"""Arabic: its letters, digits and vowel marks, the signs of Quranic text, its word ligatures, and the texts its faces are checked on."""

from importlib import resources

import msgspec

from rasm.typography.corpora import Corpus
from rasm.typography.scripts.languages import Composite, Language

# --- [COMPOSITION] ----------------------------------------------------------------------

ARABIC = Language(
    system="ARA ",
    required=frozenset({
        *range(0x060D, 0x061A + 1),
        *range(0x0621, 0x063A + 1),
        *range(0x0641, 0x0656 + 1),
        *range(0x0660, 0x0669 + 1),
        *range(0x06D6, 0x06ED + 1),
        *range(0x08F0, 0x08F2 + 1),
        *(0x066D, 0x0670, 0x0671, 0xFD3E, 0xFD3F, 0xFDF2, 0xFDF4, 0xFDFA, 0xFDFB, 0xFDFD),
    }),
    zero=0x0660,
    composites=(Composite(code=0x066B, base=0x0631, reference=0x0661, height=0.6), Composite(code=0x066C, base=0x060C, turned=True, reference=0x0661, aligned="raised")),
    word_ligatures=Language.spelled(0xFDF2, 0xFDF4, 0xFDFA, 0xFDFB) | {0xFDFD: ("بِسْمِ ٱللَّهِ ٱلرَّحْمَٰنِ ٱلرَّحِيمِ",)},
    corpus=msgspec.toml.decode(resources.files(__name__.rpartition(".")[0]).joinpath("arabic.toml").read_bytes(), type=Corpus),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ARABIC"]
