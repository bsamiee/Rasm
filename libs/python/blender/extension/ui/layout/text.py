"""Text labels, links, and bound text editing in native layouts."""

from collections.abc import Callable, Iterable
from functools import partial

import bpy
from expression import NOTHING, Ok, Option
from expression.collections import seq

from rasm.records.faults import accumulated, Outcome

from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Declaration
from ...data.rna.paths import Struct
from ..resources.icons import Icons, IconValue
from .members import bound, LocatedMembers, Member
from .rows import ConditionalRow, FUNCTIONS, icon_keywords, Iconed, Keywords, RowDraw

# --- [MODELS] ---------------------------------------------------------------------------


class Label(Iconed, frozen=True, kw_only=True):
    """Fixed text, or texts and keyword sets read each redraw and drawn untranslated, through a label function, `label_multiline` unless stated."""

    text: str | Callable[[bpy.types.Context], str | Iterable[str | Keywords]]
    function: bpy.types.Function = FUNCTIONS["label_multiline"]

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Resolves the icon once, returning the draw reading live text each redraw."""
        return Icons.value(identity, self.icon).map(lambda value: partial(self.shown, value))

    def shown(self, icon: Option[IconValue], layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws each text, the stated keywords the drawing function takes kept, its icon tinted in the region's text."""
        function = FUNCTIONS["label"] if self.function == FUNCTIONS["label_multiline"] and layout.direction == "HORIZONTAL" else self.function
        keywords = {**self.keywords, **icon_keywords(function, self.icon, icon, layout, context, lambda: (NOTHING, False))}
        read = self.text if isinstance(self.text, str) else self.text(context)
        parts: Iterable[str | Keywords] = (read,) if isinstance(read, str) else read
        translated = {"translate": False} if callable(self.text) else {}
        place = getattr(layout, function.identifier)

        def draw(part: str | Keywords) -> None:
            settings = {**keywords, **translated, **({"text": part} if isinstance(part, str) else part)}
            place(**settings if function == self.function else {name: value for name, value in settings.items() if name not in self.function.parameters or name in function.parameters})

        seq.iter(draw)(parts)


class TextBox(ConditionalRow, frozen=True, kw_only=True):
    """Blender 5.4 multi-line `UILayout.textbox` or `UILayout.textbox_with_state`."""

    target: Member
    state: Option[Member] = NOTHING
    initial_visible_lines: int = 3
    placeholder: str = ""
    text: Option[str] = NOTHING

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attachments read by the target string and optional `TextboxState` member."""
        return (*self.target.prerequisites, *(held for member in self.state.to_list() for held in member.prerequisites))

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Locates and binds the string target and optional `TextboxState` member."""
        located = accumulated(member.located(identity) for member in (self.target, *self.state.to_list()))
        return located.bind(lambda members: bound(identity, members, self.shown))

    def shown(self, held: LocatedMembers, layout: bpy.types.UILayout, _holder: Struct, _context: bpy.types.Context) -> None:
        """Draws `textbox_with_state` when a state member is bound, otherwise `textbox`."""
        _, (owner, prop_name) = held[0]
        title = self.text.default_value("")
        match held[1:]:
            case ((_, (state_owner, state_prop)),) if isinstance(textbox_state := getattr(state_owner, state_prop), bpy.types.TextboxState):
                layout.textbox_with_state(owner, prop_name, text=title, textbox_state=textbox_state, placeholder=self.placeholder)
            case _:
                layout.textbox(owner, prop_name, text=title, initial_visible_lines=self.initial_visible_lines, placeholder=self.placeholder)


class MarkdownLabel(ConditionalRow, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.label_markdown` for rich inline help and status formatting."""

    text: str | Callable[[bpy.types.Context], str]
    text_ctxt: str = ""
    translate: bool = True

    def drawn(self, _identity: Identity, /) -> Outcome[RowDraw]:
        """Returns the markdown label draw."""
        return Ok(self.shown)

    def shown(self, layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws formatted markdown text."""
        content = self.text if isinstance(self.text, str) else self.text(context)
        layout.label_markdown(text=content, text_ctxt=self.text_ctxt, translate=self.translate)


class Link(Iconed, frozen=True, kw_only=True):
    """Blender 5.4 `UILayout.link` clickable URL row."""

    url: str | Callable[[bpy.types.Context], str]
    text: str | Callable[[bpy.types.Context], str] = ""
    translate: bool = True

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Resolves optional icon once."""
        return Icons.value(identity, self.icon).map(lambda value: partial(self.shown, value))

    def shown(self, icon: Option[IconValue], layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
        """Draws the clickable URL link, filtering keywords to target parameters."""
        href = self.url if isinstance(self.url, str) else self.url(context)
        caption = self.text if isinstance(self.text, str) else self.text(context)
        function = FUNCTIONS["link"]
        chosen = {name: value for name, value in self.keywords.items() if name in function.parameters}
        iconed = icon_keywords(function, self.icon, icon, layout, context, lambda: (NOTHING, False))
        getattr(layout, function.identifier)(**{**chosen, "url": href, "text": caption, "translate": self.translate, **iconed})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Label", "Link", "MarkdownLabel", "TextBox"]
