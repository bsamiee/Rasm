"""TRZ130 and TRZ131: enum items that drop their value, and handlers, draw callbacks, and subscriptions no release reaches."""

from textwrap import dedent

from refurb_taraz.bpy_enum_items import ErrorEnumItemWithoutValue
from refurb_taraz.bpy_listeners import ErrorUnreleasedListener

# --- [CONSTANTS] ------------------------------------------------------------------------

RULES = (ErrorEnumItemWithoutValue, ErrorUnreleasedListener)
CASES = frozendict(
    items=dedent("""\
        import bpy

        def items(prop: bpy.types.EnumProperty) -> tuple[tuple[object, ...], ...]:
            return (
                *((item.identifier, item.name, item.description) for item in prop.enum_items),  # expect: TRZ130 `item.value`
                *((item.identifier, item.name, item.description, item.icon, item.value) for item in prop.enum_items),
            )
    """),
    listeners=dedent("""\
        from functools import partial

        import bpy

        def reset(_: object) -> None: ...

        def drawn() -> None: ...

        def registered() -> None:
            bpy.app.handlers.load_post.append(lambda _: None)  # expect: TRZ131 "cannot release"
            bpy.app.handlers.save_post.append(reset)  # expect: TRZ131 "cannot release"
            bpy.app.handlers.load_pre.append(reset)
            bpy.types.SpaceView3D.draw_handler_add(drawn, (), "WINDOW", "POST_PIXEL")  # expect: TRZ131 "draw handle"
            bpy.msgbus.subscribe_rna(key=bpy.types.Object, owner=object(), args=(), notify=drawn)  # expect: TRZ131 "owner"

        def unregistered() -> None:
            bpy.app.handlers.load_pre.remove(reset)
            bpy.app.handlers.load_pre.remove(partial(reset))  # expect: TRZ131 "built at the call"
    """),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def test_only_items_and_listeners_a_release_misses_report(unmatched: frozendict[str, tuple[tuple[str, ...], tuple[str, ...]]], case: str) -> None:
    """Reports enum items without a value and listeners no held name releases, and accepts full items and paired releases."""
    assert unmatched[case] == ((), ())
