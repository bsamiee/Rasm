using System.ComponentModel;
using IconPacks.Lucide;
using Rasm.Skia.Media;

namespace Rasm.Skia.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record IconGlyph(Shape.Icon Outline) {
    public HashMap<StyleState, Shape.Icon> States { get; init; }

    public static IconGlyph Of(IconGrid grid, string pathData, params Seq<(StyleState State, string Outline)> variants) => Validated(grid, pathData, variants).ThrowIfFail();

    public static Fin<IconGlyph> Validated(IconGrid grid, string pathData, params Seq<(StyleState State, string Outline)> variants)
        => (Shape.Outlined.Validated(pathData), variants.Traverse(variant => Shape.Outlined.Validated(variant.Outline).Map(path => (variant.State, new Shape.Icon(grid, path)))).As())
            .Apply((path, states) => new IconGlyph(new Shape.Icon(grid, path)) { States = toHashMap(states) }).As();

    [Description("Drawn the other way round from right to left")]
    public IconGlyph Mirroring() => new(Outline with { Mirrors = true }) { States = States.Map(static shape => shape with { Mirrors = true }) };
}

public sealed record IconFamily(HashMap<StyleRole, IconGlyph> Glyphs) {
    public static IconFamily Lucide { get; } = new([
        (StyleRole.Chevron, Drawn(Regular.ChevronRight).Mirroring()),
        (StyleRole.Checkmark, Drawn(Regular.Check, (StyleState.Mixed, Regular.Minus))),
        (StyleRole.Dismiss, Drawn(Regular.X)),
        (StyleRole.Magnifier, Drawn(Regular.Search)),
        (StyleRole.Add, Drawn(Regular.Plus)),
        (StyleRole.Subtract, Drawn(Regular.Minus)),
        (StyleRole.Overflow, Drawn(Regular.Ellipsis)),
        (StyleRole.Revert, Drawn(Regular.Undo2)),
        (StyleRole.Pin, Drawn(Regular.Pin)),
        (StyleRole.Visibility, Drawn(Regular.Eye, (StyleState.Disabled, Regular.EyeOff))),
        (StyleRole.Lock, Drawn(Regular.Lock, (StyleState.Disabled, Regular.LockOpen))),
        (StyleRole.Status, Drawn(Regular.Info, (StyleState.Good, Regular.CircleCheck),
            (StyleState.Warning, Regular.TriangleAlert), (StyleState.Refused, Regular.CircleX))),
        (StyleRole.Sorter, Drawn(Regular.ArrowUpDown, (StyleState.Chosen, Regular.ArrowUp), (StyleState.Descending, Regular.ArrowUp))),
        (StyleRole.Grip, Drawn(Regular.GripVertical)),
    ]);

    public Option<Shape.Icon> ShapeFor(StyleRole role, Option<StyleState> state = default) {
        Seq<IconGlyph> lineage = role.Lineage.Choose(Glyphs.Find);
        return state.Bind(mark => lineage.Choose(glyph => glyph.States.Find(mark)).Head) || lineage.Head.Map(static glyph => glyph.Outline);
    }

    public IconFamily With(StyleRole role, IconGlyph glyph) => this with { Glyphs = Glyphs.AddOrUpdate(role, glyph) };

    [Description("Takes the glyphs of the other family, and keeps the direction and the states it leaves out")]
    public IconFamily Combine(IconFamily overrides)
        => ReferenceEquals(this, overrides) ? this : new(Glyphs.Union(overrides.Glyphs, Merge: static (_, under, over)
            => (under.Outline.Mirrors ? over.Mirroring() : over) with { States = under.States.Union(over.States, Merge: static (_, _, next) => next) }));

    private static IconGlyph Drawn(string pathData, params Seq<(StyleState State, string Outline)> variants) => IconGlyph.Of(IconGrid.Lucide, pathData, variants);
}
