"""Draw text and links."""

from collections.abc import Callable, Iterable
from functools import partial
from typing import Final, Literal, TYPE_CHECKING, TypedDict

import bpy
from expression import option

from rasm.addons.addon import Addon
from rasm.addons.operators.operator import Draw
from rasm.addons.registration.declarations import Declaration
from rasm.datablocks.rna.structs import BpyStruct
from rasm.editors.icons import Icon, icon_declarations
from rasm.editors.interface.items import IconKeywords, LayoutIcon
from rasm.records.faults import Outcome

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Line(TypedDict, total=False):
    """Text of one label under its own built-in icon."""

    text: str
    icon: "rna_enums.IconItems"


class Label:
    """Text wrapped to the region's width, or lines read each redraw and drawn untranslated.

    `markdown` draws headers, lists, emphasis, code and links.
    """

    __slots__ = ("alignment", "icon", "markdown", "max_lines", "text", "text_ctxt", "translate")

    def __init__(
        self,
        text: str | Callable[[Addon, bpy.types.Context], str | Iterable[str | Line]],
        /,
        *,
        icon: Icon | None = None,
        text_ctxt: str = "",
        translate: bool | None = None,
        alignment: Literal["LEFT", "RIGHT", "CENTER"] = "LEFT",
        max_lines: int = 0,
        markdown: bool = False,
    ) -> None:
        """State the text, or the function reading it."""
        self.text: Final = text
        self.icon: Final = icon
        self.text_ctxt: Final = text_ctxt
        self.translate: Final = isinstance(text, str) if translate is None else translate
        self.alignment: Final = alignment
        self.max_lines: Final = max_lines
        self.markdown: Final = markdown

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Packaged icon the text sits beside."""
        return icon_declarations(option.of_optional(self.icon))

    def drawn(self, addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Resolves the icon once."""
        return LayoutIcon.of(addon, self.icon).map(lambda icon: partial(self._shown, icon))

    def _shown(self, icon: LayoutIcon, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
        read = self.text if isinstance(self.text, str) else self.text(addon, context)
        for line in (read,) if isinstance(read, str) else read:
            text = line if isinstance(line, str) else line.get("text", "")
            symbol: IconKeywords = icon.keywords(layout, context) if isinstance(line, str) or "icon" not in line else {"icon": line["icon"]}
            if self.markdown:
                layout.label_markdown(text=text, text_ctxt=self.text_ctxt, translate=self.translate)
            elif layout.direction == "HORIZONTAL":
                layout.label(text=text, text_ctxt=self.text_ctxt, translate=self.translate, **symbol)
            else:
                layout.label_multiline(text=text, text_ctxt=self.text_ctxt, translate=self.translate, alignment=self.alignment, max_lines=self.max_lines, **symbol)


class Link:
    """Text opening a web page."""

    __slots__ = ("icon", "text", "text_ctxt", "translate", "url")

    def __init__(
        self,
        url: str | Callable[[Addon, bpy.types.Context], str],
        /,
        *,
        text: str | Callable[[Addon, bpy.types.Context], str] = "",
        icon: Icon | None = None,
        text_ctxt: str = "",
        translate: bool = True,
    ) -> None:
        """State the address and the text, each fixed or read every redraw."""
        self.url: Final = url
        self.text: Final = text
        self.icon: Final = icon
        self.text_ctxt: Final = text_ctxt
        self.translate: Final = translate

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Packaged icon the text sits beside."""
        return icon_declarations(option.of_optional(self.icon))

    def drawn(self, addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Resolves the icon once."""
        return LayoutIcon.of(addon, self.icon).map(lambda icon: partial(self._shown, icon))

    def _shown(self, icon: LayoutIcon, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
        url, text = (held if isinstance(held, str) else held(addon, context) for held in (self.url, self.text))
        layout.link(url=url, text=text, text_ctxt=self.text_ctxt, translate=self.translate, **icon.keywords(layout, context))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Label", "Line", "Link"]
