using IconPacks.Lucide;
using Rasm.Skia.Media;

namespace Rasm.Skia.Styling;

public sealed record IconGlyph(Shape.Outlined Outline) {
    public HashMap<StyleState, Shape.Outlined> States { get; init; }

    public static IconGlyph Of(string pathData, params Seq<(StyleState State, string Outline)> variants)
        => new(Outlined(pathData)) { States = toHashMap(variants.Map(static variant => (variant.State, Outlined(variant.Outline)))) };

    private static Shape.Outlined Outlined(string path) => Shape.Outlined.Validated(path).ThrowIfFail();
}

public sealed record IconFamily(IconSet Set, HashMap<StyleRole, IconGlyph> Glyphs) {
    public static IconFamily Lucide { get; } = new(IconSet.Lucide, [
        (StyleRole.Chevron, IconGlyph.Of(Regular.ChevronRight)),
        (StyleRole.Checkmark, IconGlyph.Of(Regular.Check, (StyleState.Mixed, Regular.Minus))),
        (StyleRole.Dismiss, IconGlyph.Of(Regular.X)),
        (StyleRole.Magnifier, IconGlyph.Of(Regular.Search)),
        (StyleRole.Add, IconGlyph.Of(Regular.Plus)),
        (StyleRole.Subtract, IconGlyph.Of(Regular.Minus)),
        (StyleRole.Overflow, IconGlyph.Of(Regular.Ellipsis)),
        (StyleRole.Revert, IconGlyph.Of(Regular.Undo2)),
        (StyleRole.Pin, IconGlyph.Of(Regular.Pin)),
        (StyleRole.Visibility, IconGlyph.Of(Regular.Eye, (StyleState.Disabled, Regular.EyeOff))),
        (StyleRole.Lock, IconGlyph.Of(Regular.Lock, (StyleState.Disabled, Regular.LockOpen))),
        (StyleRole.Status, IconGlyph.Of(Regular.Info, (StyleState.Good, Regular.CircleCheck),
            (StyleState.Warning, Regular.TriangleAlert), (StyleState.Refused, Regular.CircleX))),
        (StyleRole.Sorter, IconGlyph.Of(Regular.ArrowUpDown, (StyleState.Chosen, Regular.ArrowUp), (StyleState.Descending, Regular.ArrowUp))),
        (StyleRole.Grip, IconGlyph.Of(Regular.GripVertical)),
    ]);

    public Option<Shape.Icon> ShapeFor(StyleRole role, Option<StyleState> state = default)
        => Glyphs.Find(role).Map(glyph => new Shape.Icon(Set, state.Bind(glyph.States.Find).IfNone(glyph.Outline)));

    public IconFamily Combine(IconFamily overrides)
        => new(overrides.Set, Glyphs.Union(overrides.Glyphs, Merge: static (_, under, over) => over with {
            States = under.States.Union(over.States, Merge: static (_, _, next) => next),
        }));
}
