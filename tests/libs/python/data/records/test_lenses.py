"""Lens laws over struct members and tuple positions, and paths that miss."""

from expression import identity, NOTHING, Some
from hypothesis import given, strategies
import msgspec
import pytest

from rasm.records.lenses import Lens

# --- [TYPES] ----------------------------------------------------------------------------


class _BaseItem(msgspec.Struct, frozen=True, kw_only=True):
    score: int


class _DerivedItem(_BaseItem, frozen=True, kw_only=True):
    tag: str


class _OtherStruct(msgspec.Struct, frozen=True, kw_only=True):
    score: int


class _Scene(msgspec.Struct, frozen=True, kw_only=True):
    title: str
    items: tuple[_DerivedItem, ...]


# --- [TESTS] ----------------------------------------------------------------------------


@given(
    title=strategies.text(min_size=1, max_size=10),
    scores=strategies.lists(strategies.integers(min_value=-1000, max_value=1000), min_size=1, max_size=5),
    replacement=strategies.integers(min_value=-1000, max_value=1000),
    delta_one=strategies.integers(min_value=-50, max_value=50),
    delta_two=strategies.integers(min_value=-50, max_value=50),
    data=strategies.data(),
)
def test_lens_obeys_get_put_put_get_and_put_put_laws(title: str, scores: list[int], replacement: int, delta_one: int, delta_two: int, data: strategies.DataObject) -> None:
    """`get` and `modify` satisfy get-put (identity), put-get, and put-put (composition) across struct fields (including inherited descriptors) and tuple indices without mutating the original."""
    scene = _Scene(title=title, items=tuple(_DerivedItem(score=score, tag=f"t{i}") for i, score in enumerate(scores)))
    index = data.draw(strategies.integers(min_value=0, max_value=len(scores) - 1))
    lens = Lens((_Scene.items, index, _BaseItem.score))

    assert lens.get(int, scene) == Some(scores[index])
    assert lens.modify(int, scene, identity) == Some(scene)

    replaced = lens.modify(int, scene, lambda _: replacement)
    assert replaced.bind(lambda updated: lens.get(int, updated)) == Some(replacement)
    assert lens.get(int, scene) == Some(scores[index])

    step_one = lens.modify(int, scene, lambda value: value + delta_one).bind(lambda updated: lens.modify(int, updated, lambda value: value * 2 + delta_two))
    composed = lens.modify(int, scene, lambda value: (value + delta_one) * 2 + delta_two)
    assert step_one == composed


def test_empty_lens_targets_root_and_refuses_wrong_replacement_type() -> None:
    """An empty lens targets the root record itself and rejects a change returning a different type."""
    item = _DerivedItem(score=7, tag="root")
    replacement = _DerivedItem(score=9, tag="next")
    assert Lens().get(_DerivedItem, item) == Some(item)
    assert Lens().modify(_DerivedItem, item, lambda _: replacement) == Some(replacement)
    assert Lens().modify(_DerivedItem, item, lambda _: "wrong-type") == NOTHING


@pytest.mark.parametrize(
    "kind,lens",
    [
        (int, Lens((_Scene.items, -1, _BaseItem.score))),
        (int, Lens((_Scene.items, 2, _BaseItem.score))),
        (int, Lens((_Scene.items, 0, _OtherStruct.score))),
        (int, Lens((_OtherStruct.score,))),
        (str, Lens((_Scene.items, 0, _BaseItem.score))),
        (int, Lens((_Scene.title, 0))),
        (int, Lens((_Scene.items, "0"))),
        (int, Lens((None,))),
    ],
)
def test_lens_returns_nothing_for_negative_or_oob_index_wrong_owner_or_wrong_kind(kind: type[object], lens: Lens) -> None:
    """Negative tuple indices, out-of-bounds indices, mismatched struct descriptors, non-index steps, and wrong leaf kinds all return `NOTHING` without invoking `change`."""
    scene = _Scene(title="main", items=(_DerivedItem(score=1, tag="a"), _DerivedItem(score=2, tag="b")))
    assert lens.get(kind, scene) == NOTHING
    assert lens.modify(kind, scene, lambda _: pytest.fail("Invalid lens must not invoke change")) == NOTHING
