"""Blender collection types, class registration, enum values and listener ownership on Python 3.13."""

from textwrap import dedent

import pytest

from refurb_taraz.bpy_collections import ErrorCollectionTypeTest
from refurb_taraz.bpy_enum_items import ErrorEnumItemWithoutValue
from refurb_taraz.bpy_listeners import ErrorUnreleasedListener
from refurb_taraz.bpy_registration import ErrorRegistration

# --- [VALUES] ---------------------------------------------------------------------------

RULES = (ErrorCollectionTypeTest, ErrorEnumItemWithoutValue, ErrorRegistration, ErrorUnreleasedListener)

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

        def hooks(first: type[bpy.types.USDHook], second: type[bpy.types.USDHook]) -> None:
            bpy.utils.register_classes_factory((first,))
            bpy.utils.register_classes_factory((first, second))  # expect: TRZ118 `register_classes_factory` "leaves earlier classes registered"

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

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("version", ["3.13"], scope="module")
def test_collection_types_registration_enum_values_and_listener_ownership(unmatched: str) -> None:
    """Report collection struct tests, multi-class factories, lost enum values and unreachable listener releases. A single USD hook can use the factory safely."""
    assert not unmatched, unmatched
