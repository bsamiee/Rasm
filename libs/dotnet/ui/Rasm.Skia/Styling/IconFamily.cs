using IconPacks.Lucide;
using Rasm.Skia.Media;

namespace Rasm.Skia.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record IconGlyph(Shape.Outlined Outline) {
    public Option<IconSet> Set { get; init; }
    public HashMap<StyleState, (Shape.Outlined Outline, Option<IconSet> Set)> States { get; init; }

    public static IconGlyph Of(string pathData, params Seq<(StyleState State, string Outline)> variants) => Validated(pathData, variants).ThrowIfFail();

    public static Fin<IconGlyph> Validated(string pathData, params Seq<(StyleState State, string Outline)> variants)
        => (Shape.Outlined.Validated(pathData),
                variants.Traverse(static variant => Shape.Outlined.Validated(variant.Outline)
                    .Map(outlined => (variant.State, (outlined, Option<IconSet>.None)))).As())
            .Apply(static (outline, states) => new IconGlyph(outline) { States = toHashMap(states) }).As();

    public Shape.Icon ShapeFor(IconSet fallback, Option<StyleState> state = default) {
        (Shape.Outlined outline, Option<IconSet> set) = state.Bind(States.Find).IfNone((Outline, Set));
        return new((set || Set).IfNone(fallback), outline);
    }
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

    public Option<Shape.Icon> ShapeFor(StyleRole role, Option<StyleState> state = default) {
        Seq<IconGlyph> lineage = role.Lineage.Choose(Glyphs.Find);
        return state.Bind(mark => lineage.Find(glyph => glyph.States.ContainsKey(mark))).Map(glyph => glyph.ShapeFor(Set, state))
            || lineage.Head.Map(glyph => glyph.ShapeFor(Set));
    }

    public IconFamily With(StyleRole role, IconGlyph glyph) => this with { Glyphs = Glyphs.AddOrUpdate(role, glyph) };

    public IconFamily Combine(IconFamily overrides) {
        return Glyphs.IsEmpty || ReferenceEquals(this, overrides) ? overrides
            : new(overrides.Set, Glyphs.Map(glyph => Stamped(glyph, Set)).Union(
                overrides.Glyphs.Map(glyph => Stamped(glyph, overrides.Set)),
                Merge: static (_, under, over) => over with { States = under.States.Union(over.States, Merge: static (_, _, next) => next) }));

        static IconGlyph Stamped(IconGlyph glyph, IconSet fallback) {
            Option<IconSet> set = glyph.Set.IfNone(fallback);
            return glyph with { Set = set, States = glyph.States.Map(variant => (variant.Outline, variant.Set || set)) };
        }
    }
}
