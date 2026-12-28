using System.Drawing;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rhino.Display;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StylePalette(Unicolour Paper, Unicolour Ink) {
    public Option<Unicolour> Horizon { get; init; }
    public Option<Unicolour> Surface { get; init; }
    public Option<Unicolour> Accent { get; init; }
}

public sealed record ViewportStyle : IDomains<ViewportStyle> {
    private static readonly ViewportStyle s_empty = new();

    public ViewportBackground Background { get; init; } = new();
    public ViewportFace Front { get; init; } = new();
    public ViewportFace Back { get; init; } = new();
    public ViewportLighting Lighting { get; init; } = new();
    public ViewportShadows Shadows { get; init; } = new();
    public ViewportGround Ground { get; init; } = new();
    public ViewportWorkflow Workflow { get; init; } = new();
    public ViewportGrid Grid { get; init; } = new();
    public ViewportLines Lines { get; init; } = new();
    public ViewportIsocurves Isocurves { get; init; } = new();
    public ViewportSubDReflection SubDReflection { get; init; } = new();
    public ViewportPoints Points { get; init; } = new();
    public ViewportControlPolygons ControlPolygons { get; init; } = new();
    public ViewportSection Section { get; init; } = new();
    public ViewportLocked Locked { get; init; } = new();
    public ViewportScene Scene { get; init; } = new();
    public ViewportRendering Rendering { get; init; } = new();
    public ViewportEffects Effects { get; init; } = new();
    public ViewportContours Contours { get; init; } = new();
    public ViewportParallelLines ParallelLines { get; init; } = new();
    public ViewportPainting Painting { get; init; } = new();

    // --- [FIELDS]

    public static Seq<Property<ViewportStyle>> Fields => ModeSettings.Fields;

    public static Seq<DomainRule<ViewportStyle>> Domains => ModeSettings.Domains;

    internal bool IsEmpty => this == s_empty;

    public Differences<ViewportStyle> Changes() => Differences.Between(s_empty, this);

    public ViewportStyle Without(Key field) => Changes().Rows.Find(row => row.Key == field).Map(row => row.Without(this).ThrowIfFail()).IfNone(this);

    public ViewportStyle Rebased(ViewportStyle from, ViewportStyle onto)
        => Differences.Between(from, onto).Except(Differences.Between(from, this)).Over(this).ThrowIfFail();

    public static ViewportStyle operator +(ViewportStyle basis, ViewportStyle over) => over.IsEmpty ? basis : over.Implied().Rebased(s_empty, basis);

    public static ViewportStyle operator -(ViewportStyle style, ViewportStyle basis) => style.Rebased(basis, s_empty);

    public HashSet<Key> Idle() {
        Seq<(Key Group, Property<ViewportStyle, Option<bool>> Visible)> off = ModeSettings.Switches.Filter(held => held.Visible.Read(this).Flatten() == Some(false)).Strict();
        Seq<Difference<ViewportStyle>> stated = Changes().Rows.Strict();
        HashSet<Key> keys = toHashSet(stated.Map(static row => row.Key));
        return toHashSet(stated.Filter(row => off.Exists(held => row.Key != held.Visible.Key && row.Key.Within(held.Group)) || Overruled(row)).Map(static row => row.Key));

        bool Overruled(Difference<ViewportStyle> row) {
            ViewportStyle alone = row.Over(s_empty).ThrowIfFail();
            ViewportStyle implied = alone.Implied();
            return implied != alone && Differences.Between(alone, implied).Rows.Exists(needed => keys.Contains(needed.Key) && needed.Over(this).ThrowIfFail() != this);
        }
    }

    internal ViewportStyle Implied() {
        (ViewportFace front, ViewportFace back) = (Front.Implied(), Back.Implied());
        return this with {
            Background = Background.Implied(),
            Front = front,
            Back = back,
            Lighting = Lighting.Implied(),
            Shadows = Shadows.Implied(),
            Ground = Ground.Implied(),
            Workflow = Workflow.Implied(),
            Grid = Grid.Implied(),
            Lines = Lines.Each(static line => line.Implied()),
            Isocurves = Isocurves.Implied(),
            SubDReflection = SubDReflection.Implied(),
            ControlPolygons = ControlPolygons.Implied(),
            Section = Section.Implied(),
            Locked = Locked.Implied(),
            Scene = Scene with {
                Shaded = Scene.Shaded || front.Source.Map(static _ => true),
                Transparent = Scene.Transparent || front.Material.Clear || back.Material.Clear,
            },
            Contours = Contours.Implied(),
            ParallelLines = ParallelLines.Implied(),
            Painting = Painting.Implied(),
        };
    }

    public static IO<ViewportStyle> Read(DisplayModeDescription mode) => ModeStore.Style(mode);

    // --- [PALETTE]

    public StylePalette Palette()
        => new(
            RhinoTheme.ToUnicolour(Background.TopLeft.IfNone(Color.White)),
            RhinoTheme.ToUnicolour((Lines.Ink || Section.EdgeColor || Shadows.Color).IfNone(Color.Black))) {
            Horizon = Background.BottomLeft.Filter(color => Background.TopLeft != Some(color)).Map(RhinoTheme.ToUnicolour),
            Surface = Front.Shown.Map(RhinoTheme.ToUnicolour),
            Accent = Section.Fill.Map(RhinoTheme.ToUnicolour),
        };

    public ViewportStyle Recolored(StylePalette palette, double weight = 1d, bool ambient = false) {
        StylePalette seed = Palette();
        Option<Color> Inked(Option<Color> color) => color.Map(held => held.Shifted(seed.Ink, palette.Ink));
        Option<Color> Papered(Option<Color> color) => color.Map(held => held.Shifted(seed.Paper, palette.Paper));
        Option<Color> Lowered(Option<Color> color) => color.Map(held => held.Shifted(seed.Horizon.IfNone(seed.Paper), palette.Horizon.IfNone(palette.Paper)));
        Option<Color> ink = Conversions.Present(!palette.Ink.Equals(seed.Ink), palette.Ink).Map(RhinoTheme.ToColor);
        ViewportLineStyle Drawn(ViewportLineStyle line) => line with {
            Color = line.IsFixed ? Inked(line.Color) : line.Color,
            Pixels = line.Pixels.Map(pixels => pixels > 0f && weight is not 1d ? float.Max(0.25f, float.Round(pixels * (float)weight, 2, MidpointRounding.AwayFromZero)) : pixels),
            ObjectScale = line.ObjectScale.Map(scale => scale * (float)weight),
        };
        return this with {
            Background = Background with {
                TopLeft = Papered(Background.TopLeft),
                TopRight = Papered(Background.TopRight),
                BottomLeft = Lowered(Background.BottomLeft),
                BottomRight = Lowered(Background.BottomRight),
            },
            Front = palette.Surface.Filter(color => !seed.Surface.Exists(color.Equals)).Map(RhinoTheme.ToColor).Map(Front.Painted).IfNone(Front),
            Lines = Lines.Each(line => line.IsFixed || line.IsHidden ? Drawn(line) : ink.Map(color => Drawn(line) with { Color = color, ColorSource = None, Darkening = None }).IfNone(() => Drawn(line)))
                with { Curves = Drawn(Lines.Curves) },
            Section = Section with {
                EdgeColor = Inked(Section.EdgeColor),
                Fill = palette.Accent.Filter(color => !seed.Accent.Exists(color.Equals)).Map(RhinoTheme.ToColor) || Section.Fill,
                EdgePixels = Section.EdgePixels.Map(pixels => pixels > 0 ? int.Max(1, (int)double.Round(pixels * weight, MidpointRounding.AwayFromZero)) : pixels),
            },
            Lighting = ambient ? Lighting with { Ambient = Inked(Lighting.Ambient) || Some(RhinoTheme.ToColor(palette.Ink)) } : Lighting,
            Shadows = Shadows with { Color = Inked(Shadows.Color) },
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class StyleColors {
    extension(Option<Color> color) {
        internal Option<Color> Unnamed() => color.Map(static held => held.Unnamed());
    }

    extension(Color color) {
        internal Color Unnamed() => color.IsEmpty ? color : Color.FromArgb(color.ToArgb());

        internal Color Shifted(Unicolour from, Unicolour to) {
            (double light, double a, double b) = RhinoTheme.ToUnicolour(color).GetRepresentation(ColourSpace.Oklab);
            (double oldLight, double oldA, double oldB) = from.GetRepresentation(ColourSpace.Oklab);
            (double newLight, double newA, double newB) = to.GetRepresentation(ColourSpace.Oklab);
            return from.Equals(to) ? color : RhinoTheme.ToColor(new Unicolour(ColourSpace.Oklab, light + newLight - oldLight, a + newA - oldA, b + newB - oldB));
        }
    }
}
