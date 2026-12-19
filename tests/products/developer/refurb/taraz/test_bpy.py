"""TRZ105, TRZ130, and TRZ131: type tests against RNA collection structs, enum items that drop their value, and listeners no release reaches, typed as Blender's Python 3.13 runs them."""

from textwrap import dedent

import pytest
from refurb_taraz.bpy_collections import ErrorCollectionTypeTest
from refurb_taraz.bpy_enum_items import ErrorEnumItemWithoutValue
from refurb_taraz.bpy_listeners import ErrorUnreleasedListener

# --- [CONSTANTS] ------------------------------------------------------------------------

RULES = (ErrorCollectionTypeTest, ErrorEnumItemWithoutValue, ErrorUnreleasedListener)
CASES = frozendict(
    tested=dedent("""\
        import bpy

        Stack = bpy.types.ObjectModifiers
        Kinds = Stack | object

        def tested(item: object) -> tuple[bool, ...]:
            return (
                isinstance(item, bpy.types.ObjectModifiers),  # expect: TRZ105 `bpy.types.ObjectModifiers`
                issubclass(type(item), bpy.types.ObjectModifiers),  # expect: TRZ105 `bpy.types.ObjectModifiers`
                isinstance(item, (bpy.types.Object, (bpy.types.ObjectModifiers, bpy.types.bpy_prop_collection | bpy.types.ObjectModifiers))),  # expect: TRZ105 @46 `bpy.types.ObjectModifiers`; TRZ105 @105 `bpy.types.ObjectModifiers`
                isinstance(item, Stack),  # expect: TRZ105 `bpy.types.ObjectModifiers`
                isinstance(item, Kinds),  # expect: TRZ105 `bpy.types.ObjectModifiers`
            )

        def matched(item: object) -> bool:
            match item:
                case bpy.types.ObjectModifiers():  # expect: TRZ105 `bpy.types.ObjectModifiers`
                    return True
                case _:
                    return False
    """),
    items=dedent("""\
        import bpy

        def items(prop: bpy.types.EnumProperty) -> bpy.props._PropertyDeferred:
            return bpy.props.EnumProperty(items=(
                *((item.identifier, item.name, item.description) for item in prop.enum_items),  # expect: TRZ130 `item.value`
                *((item.identifier, item.name, item.description, item.icon, item.value) for item in prop.enum_items),
            ))
    """),
    listeners=dedent("""\
        from functools import partial

        import bpy

        def reset(_: object) -> None: ...

        def drawn() -> None: ...

        def register() -> None:
            bpy.app.handlers.load_post.append(lambda _: None)  # expect: TRZ131 "cannot release"
            bpy.app.handlers.save_post.append(reset)  # expect: TRZ131 "cannot release"
            bpy.app.handlers.load_pre.append(reset)
            bpy.types.SpaceView3D.draw_handler_add(drawn, (), "WINDOW", "POST_PIXEL")  # expect: TRZ131 "draw handle"
            bpy.msgbus.subscribe_rna(key=bpy.types.Object, owner=object(), args=(), notify=drawn)  # expect: TRZ131 "owner"

        def unregister() -> None:
            bpy.app.handlers.load_pre.remove(reset)
            bpy.app.handlers.load_pre.remove(partial(reset))  # expect: TRZ131 "built at the call"
    """),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize("version", ["3.13"], scope="module")
def test_only_collection_tests_dropped_values_and_unreleased_listeners_report(unmatched: frozendict[str, tuple[tuple[str, ...], tuple[str, ...]]], case: str) -> None:
    """A type test naming the collection struct reports once per reference, through nested tuples, `|` unions, and class and union aliases, an enum item tuple without `value` reports, and a listener no held name releases reports.

    The owning `Object`, the `bpy_prop_collection` base every collection value matches, a full item tuple, and a release naming the registered function pass.
    """
    assert unmatched[case] == ((), ())
