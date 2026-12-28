using System.Drawing;
using System.Globalization;
using System.Numerics;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Render;
using Rasm.Skia.Editing.Values;
using Rhino;

namespace Darkroom.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record FrameRatio {
    internal sealed record Whole : FrameRatio;
    internal sealed record Crop : FrameRatio;
    internal sealed record Proportion(int Wide, int Tall) : FrameRatio;

    internal sealed record Paper(SheetSize Size, SheetOrientation Orientation, double Dpi = 300d) : FrameRatio {
        public bool Metric => Size.Convention == DraftingConvention.Iso;

        public UnitSystem PrintUnit => Metric ? UnitSystem.Centimeters : UnitSystem.Inches;

        public Size Pixels {
            get {
                (UnitsNet.Length width, UnitsNet.Length height) = Orientation.Extent(Size);
                return new Size(int.CreateChecked(double.Round(width.Inches.ToDouble() * Dpi, MidpointRounding.AwayFromZero)),
                    int.CreateChecked(double.Round(height.Inches.ToDouble() * Dpi, MidpointRounding.AwayFromZero)));
            }
        }

        public RenderSize.Fixed RenderSize => new(Pixels) { Print = Some(new PrintResolution(Dpi, PrintUnit)) };

        internal Option<Factor> SheetAspect {
            get {
                (UnitsNet.Length width, UnitsNet.Length height) = Orientation.Extent(Size);
                return Factor.Validated((float)(width.Meters.ToDouble() / height.Meters.ToDouble())).ToOption();
            }
        }
    }

    public static FrameRatio ThreeTwo { get; } = new Proportion(3, 2);
    public static FrameRatio SixteenNine { get; } = new Proportion(16, 9);
    public static FrameRatio TwoOne { get; } = new Proportion(2, 1);
    public static FrameRatio Square { get; } = new Proportion(1, 1);

    public static Seq<RenderSize.Fixed> Presets(double aspect)
        => Seq(2160, 4320, 5760).Map(width => new RenderSize.Fixed(Extent(width, aspect)));

    public static Size Extent(int width, double aspect)
        => new(width, int.Max(1, int.CreateSaturating(double.Round(width / aspect, MidpointRounding.AwayFromZero))));

    public static RegionInfo RegionOf(CultureInfo culture) => culture.IsNeutralCulture || culture.Equals(CultureInfo.InvariantCulture) ? RegionInfo.CurrentRegion : new(culture.Name);

    public static Seq<Paper> Regional(RegionInfo region, double dpi = 300d)
        => (region.IsMetric
            ? Seq(SheetSize.Standard.A1, SheetSize.Standard.A2, SheetSize.Standard.A3)
            : Seq(SheetSize.Standard.ArchD, SheetSize.Standard.ArchC, SheetSize.Standard.ArchB, SheetSize.Standard.AnsiC))
            .Map(size => new Paper(size, SheetOrientation.Landscape, dpi));

    public Option<Factor> Aspect
        => this switch {
            Whole or Crop => None,
            Proportion ratio => Factor.Validated((float)ratio.Wide / ratio.Tall).ToOption(),
            Paper paper => paper.SheetAspect,
        };

    public double AspectAt(Size view)
        => Aspect.Map(static factor => (double)(float)factor).IfNone(() => view is { Width: > 0, Height: > 0 } ? (double)view.Width / view.Height : 1d);

    public Option<UnitRect> Area(Size view)
        => Aspect.Filter(_ => view is { Width: > 0, Height: > 0 })
            .Map(wide => (float)wide * view.Height / view.Width)
            .Map(static across => across switch {
                > 1f => new Vector2(1f, 1f / across),
                _ => new Vector2(across, 1f),
            })
            .Map(static share => new UnitRect(UnitPoint.Clamped((Vector2.One - share) / 2f), UnitPoint.Clamped((Vector2.One + share) / 2f)));

    public UnitRect Resized(UnitRect prior, UnitRect moved, Size view)
        => prior.Low == moved.Low ? Resized(prior, prior.Low, moved.High, view) : Resized(prior, prior.High, moved.Low, view);

    public UnitRect Resized(UnitRect prior, UnitPoint fixedCorner, UnitPoint pointer, Size view) {
        Vector2 anchored = fixedCorner.Vector;
        Vector2 direction = new(fixedCorner.X == prior.Low.X ? 1f : -1f, fixedCorner.Y == prior.Low.Y ? 1f : -1f);
        Vector2 requested = (pointer.Vector - anchored) * direction;
        Vector2 extent = Area(view).Map(area => {
            Vector2 span = area.High.Vector - area.Low.Vector;
            return span * float.Min(requested.X / span.X, requested.Y / span.Y);
        }).IfNone(requested);
        Vector2 moved = anchored + extent * direction;
        return requested.X * view.Width >= 1f && requested.Y * view.Height >= 1f
            ? new UnitRect(UnitPoint.Clamped(Vector2.Min(anchored, moved)), UnitPoint.Clamped(Vector2.Max(anchored, moved)))
            : prior;
    }
}
