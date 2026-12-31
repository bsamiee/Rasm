"""Graded media, their panel sizes, standard views, and attribute definitions."""

from collections.abc import Iterable, Mapping
from enum import auto
from typing import Final

from rasm.mahak.rubric.attributes import Attribute, ATTRIBUTE_FLOOR, HALF_STEP_LIMIT, markdown_table, PASS_GRADE
from rasm.mahak.views.shots import View
from rasm.records.structs import FieldEnum

# --- [VALUES] ---------------------------------------------------------------------------

_PRINT_MEANINGS: Final[Mapping[Attribute, str]] = {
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

_PRINT_VIEWS: Final = (View.SHEET, View.HAND, View.LOUPE, View.MICROSCOPE, View.TILTED)

# --- [TYPES] ----------------------------------------------------------------------------


class Medium(FieldEnum):
    """Graded medium with its minimum panel size, standard views, and judge guidance."""

    MATERIAL = (
        auto(),
        2,
        (View.WALL, View.ARM, View.HAND, View.LOUPE, View.MICROSCOPE, View.GRAZING, View.OBJECT, View.MOVING_LIGHT, View.APPROACH, View.SAMPLES, View.MAPS),
        "Judge the material and the processes evident in its shape, reflection, transmission and changes of scale.",
        {},
    )
    SCENE = (
        auto(),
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
        auto(),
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
        auto(),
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
    PRINT = auto(), 3, _PRINT_VIEWS, "Judge the ink, the stock and the press that joined them.", _PRINT_MEANINGS
    PATTERN = auto(), 3, (View.REPEAT, *_PRINT_VIEWS), "Judge the motif over its repeats, then as a print.", _PRINT_MEANINGS
    INTERFACE = (
        auto(),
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

    @property
    def uses_controlled_lighting(self) -> bool:
        """Whether lighting and exposure are controlled externally rather than part of the subject."""
        return self in {Medium.MATERIAL, Medium.PRINT, Medium.PATTERN}

    @property
    def uses_physical_scale(self) -> bool:
        """Whether physical width in meters governs relief, variety, and detail coverage."""
        return self.uses_controlled_lighting or self is Medium.EFFECT

    def context(self, attributes: Iterable[Attribute] = tuple(Attribute), /) -> str:
        """Judge prompt text describing this medium, its attribute meanings, and surface grade anchors."""
        asked = tuple(attributes)
        meant = (f"- {attribute.label}: {self.meanings[attribute]}" for attribute in asked if attribute in self.meanings)
        anchors = 5.0, 8.0, HALF_STEP_LIMIT, ATTRIBUTE_FLOOR, PASS_GRADE, 10.0
        looks = (
            f"{attribute.label}\n\n{markdown_table(('Grade', 'Picture'), ((f'{grade:g}', look) for grade, look in zip(anchors, attribute.looks, strict=True)))}"
            for attribute in asked
            if self in {Medium.MATERIAL, Medium.SCENE}
        )
        return "\n\n".join(filter(None, ("\n".join((self.lead, *meant)), *looks)))
