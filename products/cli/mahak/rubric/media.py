"""The media a grade is given in, each with its judges, its views and what the ten attributes ask of it."""

from collections.abc import Iterable, Mapping
from enum import StrEnum
from typing import Final, Self

from rasm.mahak.rubric.attributes import Attribute, table
from rasm.mahak.views.shots import View

# --- [VALUES] ---------------------------------------------------------------------------

_INK: Final[Mapping[Attribute, str]] = {
    Attribute.COLOR: "Inks, overprint and paper white",
    Attribute.RELIEF: "Ink film, bite, emboss, paper tooth",
    Attribute.SHINE: "Wet, matte and metal ink on paper",
    Attribute.LIGHT_WITHIN: "Ink lets paper through, dot gain",
    Attribute.FORMATION: "Plates, screen angles, register and press",
    Attribute.VARIETY: "Dots and strokes differ, a motif has no seam",
    Attribute.DETAIL: "Dot form and fiber at 1 cm across",
    Attribute.MOTION: "Gloss and moiré turn with the tilt",
    Attribute.HISTORY: "Wear of plate, set-off, fade and fold",
    Attribute.BEAUTY: "Sheet one would frame",
}
_SHEETS: Final = (View.SHEET, View.HAND, View.LOUPE, View.MICROSCOPE, View.TILTED)

# --- [TYPES] ----------------------------------------------------------------------------


class Medium(StrEnum):
    """What a thing is graded as, with the judges a study of it takes, more where people agree less, and the views that make it complete."""

    MATERIAL = (
        "material",
        2,
        (View.WALL, View.ARM, View.HAND, View.LOUPE, View.MICROSCOPE, View.GRAZING, View.OBJECT, View.MOVING_LIGHT, View.APPROACH, View.SAMPLES, View.MAPS),
        "Judge the material and the processes evident in its shape, reflection, transmission and changes of scale.",
    )
    SCENE = (
        "scene",
        2,
        (View.CAMERA_PATH, View.ESTABLISHING, View.SUBJECT, View.CLOSE),
        "Judge the frame as a film and each thing the camera reaches as a material.",
        {
            Attribute.COLOR: "Palette of the frame, and the hues of each substance in it",
            Attribute.RELIEF: "Space, focus and light model the bodies, and surfaces hold their form up close",
            Attribute.SHINE: "Each surface answers the lights of the scene as its substance does",
            Attribute.LIGHT_WITHIN: "Air, haze, glass and skin hold light",
            Attribute.FORMATION: "Things stand where use, weight and building put them",
            Attribute.VARIETY: "No object, plant or stain comes back",
            Attribute.DETAIL: "Things hold as the camera comes close",
            Attribute.MOTION: "Camera moves with weight, nothing crawls or pops",
            Attribute.HISTORY: "Signs of use, weather and change fit the place",
            Attribute.BEAUTY: "Frame one would hang",
        },
    )
    FILM = (
        "film",
        2,
        (View.TAKE,),
        "Judge the recording, its lens and its stock.",
        {
            Attribute.COLOR: "Palette, skin and neutral grays, no clipped hue",
            Attribute.RELIEF: "Depth, focus and light model the bodies",
            Attribute.SHINE: "Highlights roll off, halation and flare fit",
            Attribute.LIGHT_WITHIN: "Air, haze, skin and glass hold light",
            Attribute.FORMATION: "Lens, stock and process agree in one frame",
            Attribute.VARIETY: "Grain is new in each frame, no two takes alike",
            Attribute.DETAIL: "Frame holds at 1:1, grain has form",
            Attribute.MOTION: "Cadence, blur of the shutter, no crawl",
            Attribute.HISTORY: "Gate weave, dust and fade fit the stated age",
            Attribute.BEAUTY: "Frame one would hang",
        },
    )
    EFFECT = (
        "effect",
        3,
        (View.RUN,),
        "Judge the whole run from birth to end, over each ground it stands on.",
        {
            Attribute.COLOR: "Heat, density and medium set the hue",
            Attribute.RELIEF: "Volume, edges and layers have form",
            Attribute.SHINE: "Glints, spray and embers answer the lights",
            Attribute.LIGHT_WITHIN: "Smoke, water and flame scatter and shade",
            Attribute.FORMATION: "Motion follows forces, wind and source",
            Attribute.VARIETY: "No sprite, swirl or cycle comes back",
            Attribute.DETAIL: "Large motion breaks into small",
            Attribute.MOTION: "Speed, weight and life, start to end",
            Attribute.HISTORY: "Leaves soot, wetness, dust or ripples behind",
            Attribute.BEAUTY: "Timing and shape one wants to see again",
        },
    )
    PRINT = "print", 3, _SHEETS, "Judge the ink, the stock and the press that joined them.", _INK
    PATTERN = "pattern", 3, (View.REPEAT, *_SHEETS), "Judge the motif over its repeats, then as a print.", _INK
    INTERFACE = (
        "interface",
        3,
        (View.STATES,),
        "Judge the interface in use, in the appearance, ground and scale each clip shows.",
        {
            Attribute.COLOR: "Roles, contrast and both appearances",
            Attribute.RELIEF: "Layers, edges and shadows show what lies above",
            Attribute.SHINE: "Glass and glints answer background and pointer",
            Attribute.LIGHT_WITHIN: "Blur, tint and thickness bend what lies behind",
            Attribute.FORMATION: "State follows input, parts share one physics",
            Attribute.VARIETY: "Holds for long text, empty, full and wide",
            Attribute.DETAIL: "Pixel sharp at its scale, curves clean",
            Attribute.MOTION: "Answers in the next frame, no dropped frame",
            Attribute.HISTORY: "Pressed, visited, loading and undone show",
            Attribute.BEAUTY: "Calm at rest, clear at a glance",
        },
    )

    judges: int
    views: tuple[View, ...]
    lead: str
    meanings: Mapping[Attribute, str]

    def __new__(cls, name: str, judges: int, views: tuple[View, ...], lead: str, meanings: Mapping[Attribute, str] = {}) -> Self:
        """Builds a medium that holds its count of judges, its views and what to look at in it."""
        member = str.__new__(cls, name)
        member._value_, member.judges, member.views, member.lead, member.meanings = name, judges, views, lead, meanings
        return member

    @property
    def digitized(self) -> bool:
        """Whether a scan or a recording shows the real thing whole, as of film, tape, a sheet or a screen. A scanned surface has lost its light and stands as an opponent."""
        return self not in {Medium.MATERIAL, Medium.SCENE}

    @property
    def lit(self) -> bool:
        """Whether a lamp and a camera of somebody's choice light and expose the thing, as a surface or a sheet. Films, screens, flames and scenes bring a light of their own, which is graded with them."""
        return self in {Medium.MATERIAL, Medium.PRINT, Medium.PATTERN}

    @property
    def scaled(self) -> bool:
        """Whether a thing has a size in meters by which its relief, variety and detail are judged, which the frame of a film, a scene or a screen leaves to whoever sees it."""
        return self in {Medium.MATERIAL, Medium.EFFECT, Medium.PRINT, Medium.PATTERN}

    def context(self, attributes: Iterable[Attribute] = tuple(Attribute), /) -> str:
        """Tells a judge what to look at in this medium, what some attributes mean in it and, on a surface, what the steps of each look like."""
        asked = tuple(attributes)
        meant = (f"- {attribute.label}: {self.meanings[attribute]}" for attribute in asked if attribute in self.meanings)
        looks = (
            f"{attribute.label}\n\n{table(('Grade', 'Picture'), ((f'{grade:g}', look) for grade, look in attribute.looks.items()))}" for attribute in asked if self in {Medium.MATERIAL, Medium.SCENE}
        )
        return "\n\n".join(filter(None, ("\n".join((self.lead, *meant)), *looks)))
