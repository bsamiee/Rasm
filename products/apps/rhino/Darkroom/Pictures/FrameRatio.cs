using System.Drawing;
using System.Globalization;
using System.Numerics;
using Rasm.Drafting.Sheets;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Render;
using Rhino;

namespace Darkroom.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record FrameRatio {
    internal sealed record Whole : FrameRatio;
    internal sealed record Crop : FrameRatio;
    internal sealed record Proportion(int Wide, int Tall) : FrameRatio;

    internal sealed record Paper(SheetSize Size, SheetOrientation Orientation, double Dpi = 300d) : FrameRatio {
        internal (UnitsNet.Length Width, UnitsNet.Length Height) Sides => Orientation.Extent(Size);

        public Size Pixels => new(Dots(Sides.Width), Dots(Sides.Height));

        public RenderSize.Fixed RenderSize
            => new(Pixels) { Print = Some(new PrintResolution(Dpi, Size.IsMetric ? UnitSystem.Centimeters : UnitSystem.Inches)) };

        private int Dots(UnitsNet.Length side) => int.CreateChecked(double.Round(side.Inches.ToDouble() * Dpi, MidpointRounding.AwayFromZero));
    }

    public static Seq<FrameRatio> Formats { get; } = Seq((3, 2), (16, 9), (2, 1), (1, 1), (4, 5), (9, 16))
        .Map<FrameRatio>(static sides => new Proportion(sides.Item1, sides.Item2)).Strict();

    public static Seq<RenderSize.Fixed> Presets(double aspect)
        => Seq(2160, 4320, 5760).Map(width => new RenderSize.Fixed(Extent(width, aspect)));

    public static Size Extent(int width, double aspect)
        => new(width, int.Max(1, int.CreateSaturating(double.Round(width / aspect, MidpointRounding.AwayFromZero))));

    public static Size Within(int side, double aspect)
        => Extent(aspect >= 1d ? side : int.Max(1, int.CreateSaturating(double.Round(side * aspect, MidpointRounding.AwayFromZero))), aspect);

    public static Seq<Paper> Regional(CultureInfo culture)
        => (Metric(culture)
            ? Seq(SheetSize.A1, SheetSize.A2, SheetSize.A3)
            : Seq(SheetSize.ArchD, SheetSize.ArchC, SheetSize.ArchB, SheetSize.AnsiC))
            .Map(static size => new Paper(size, SheetOrientation.Landscape));

    public static Seq<Paper> Sheets(CultureInfo culture, double dpi) {
        bool metric = Metric(culture);
        return toSeq(SheetSize.Published.OrderBy(size => size.IsMetric != metric))
            .Bind(size => toSeq(SheetOrientation.Items).Map(orientation => new Paper(size, orientation, dpi)));
    }

    private static bool Metric(CultureInfo culture)
        => (culture.IsNeutralCulture || culture.Equals(CultureInfo.InvariantCulture) ? RegionInfo.CurrentRegion : new RegionInfo(culture.Name)).IsMetric;

    public string Title(CultureInfo culture)
        => this switch {
            Whole => Wording.Write(culture, "Frame.Whole"),
            Crop => Wording.Write(culture, "Frame.Crop"),
            Proportion { Wide: 1, Tall: 1 } => Wording.Write(culture, "Frame.Square"),
            Proportion { Wide: var wide, Tall: var tall } => Wording.Write(culture, "Frame.Ratio", ("wide", wide), ("tall", tall)),
            Paper { Size.Name: var name, Orientation: var orientation } => Wording.Write(culture,
                orientation == SheetOrientation.Portrait ? "Frame.Portrait" : "Frame.Landscape", ("sheet", name)),
        };

    public Option<Factor> Aspect
        => this switch {
            Whole or Crop => None,
            Proportion ratio => Factor.Validated((float)ratio.Wide / ratio.Tall).ToOption(),
            Paper { Sides: var (width, height) } => Factor.Validated((float)(width / height).ToDouble()).ToOption(),
        };

    public double AspectAt(Size view)
        => Aspect.Map(static factor => (double)(float)factor).IfNone(() => view is { Width: > 0, Height: > 0 } ? (double)view.Width / view.Height : 1d);

    public Option<UnitRect> Area(Size view)
        => Aspect.Filter(_ => view is { Width: > 0, Height: > 0 }).Map(proportion => UnitRect.Fitted(proportion, new Vector2(view.Width, view.Height)));
}
