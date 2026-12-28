"""Words and labels of identifiers and of names in other scripts."""

import unicodedata

import pytest

from rasm.records.names import label, words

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
        ("石材Rough", ("石材", "Rough")),
    ],
)
def test_words_splits_case_changes_acronyms_digits_and_separators(name: str, expected: tuple[str, ...]) -> None:
    """`words` splits at case transitions, digit runs and separators, keeps acronym runs whole, and loses no letter, mark or joiner of any script."""
    assert words(name) == expected


def test_label_capitalizes_each_word_and_keeps_acronyms() -> None:
    """Labels read as titles from snake case and class names alike."""
    assert tuple(map(label, ("rim_light", "HDRTone", "FALL_OFF", "", "été_doux", "نور_کناری"))) == ("Rim Light", "HDR Tone", "FALL OFF", "", "Été Doux", "نور کناری")
