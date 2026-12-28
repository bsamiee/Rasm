"""Persian: its letters, digits and vowel marks, the forms it takes over the Arabic ones, its own signs, and the texts its faces are checked on."""

from importlib import resources

import msgspec

from rasm.typography.corpora import Corpus
from rasm.typography.scripts.languages import Composite, Language

# --- [COMPOSITION] ----------------------------------------------------------------------

PERSIAN = Language(
    system="FAR ",
    required=frozenset({
        *range(0x0621, 0x0624 + 1),
        *range(0x0626, 0x063A + 1),
        *range(0x0641, 0x064A + 1),
        *range(0x064B, 0x0652 + 1),
        *range(0x06F0, 0x06F9 + 1),
        *(0x060B, 0x0654, 0x0670, 0x067E, 0x0686, 0x0698, 0x06A9, 0x06AF, 0x06C0, 0x06CC, 0xFDFC),
    }),
    zero=0x06F0,
    localized=frozendict({0x0643: 0x06A9, 0x064A: 0x06CC, 0x0664: 0x06F4, 0x0665: 0x06F5, 0x0666: 0x06F6}),
    composites=(
        Composite(code=0x06F7, base=0x06F8, turned=True, redrawn=True),
        Composite(code=0x066B, base=0x0631, reference=0x06F1, height=0.6),
        Composite(code=0x066B, base=0x002F, local=True),
        Composite(code=0x066C, base=0x060C, turned=True, reference=0x06F1, aligned="raised"),
        Composite(code=0x066C, base=0x060C, turned=True, aligned="baseline", local=True),
    ),
    word_ligatures=Language.spelled(0xFDFC) | {0x060B: ("فرٰ",)},
    corpus=msgspec.toml.decode(resources.files(__name__.rpartition(".")[0]).joinpath("persian.toml").read_bytes(), type=Corpus),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PERSIAN"]
