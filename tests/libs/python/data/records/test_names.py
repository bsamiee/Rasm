"""Words of identifiers and of names in other scripts."""

import unicodedata

import pytest

from rasm.records.names import words

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize(
    "name,expected",
    [
        ("", ()),
        ("___---   ///", ()),
        ("simple", ("simple",)),
        ("ALLCAPS", ("ALLCAPS",)),
        ("camelCase", ("camel", "Case")),
        ("HDRTone", ("HDR", "Tone")),
        ("XMLHTTPRequest", ("XMLHTTP", "Request")),
        ("RGB2HSV", ("RGB", "2", "HSV")),
        ("v001_render-pass 2.exr", ("v", "001", "render", "pass", "2", "exr")),
        ("12345", ("12345",)),
        ("École_d'ÉtéHDR", ("École", "d", "Été", "HDR")),
        (unicodedata.normalize("NFD", "ÉcoleÉté"), (unicodedata.normalize("NFD", "École"), unicodedata.normalize("NFD", "Été"))),
        ("نقشه‌های_سنگ مَرمَر", ("نقشه‌های", "سنگ", "مَرمَر")),
        ("HDRنور۲", ("HDR", "نور", "۲")),
    ],
)
def test_words_splits_case_changes_acronyms_digits_and_separators(name: str, expected: tuple[str, ...]) -> None:
    """`words` splits at case transitions, digit runs and separators, keeps acronym runs whole, and loses no letter, mark or joiner of any script."""
    assert words(name) == expected
