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
    public static FrameRatio FourFive { get; } = new Proportion(4, 5);
    public static FrameRatio NineSixteen { get; } = new Proportion(9, 16);

    public static Seq<FrameRatio> Formats { get; } = [ThreeTwo, SixteenNine, TwoOne, Square, FourFive, NineSixteen];

    public static Seq<RenderSize.Fixed> Presets(double aspect)
        => Seq(2160, 4320, 5760).Map(width => new RenderSize.Fixed(Extent(width, aspect)));

    public static Size Extent(int width, double aspect)
        => new(width, int.Max(1, int.CreateSaturating(double.Round(width / aspect, MidpointRounding.AwayFromZero))));

    public static Size Within(int side, double aspect)
        => Extent(aspect >= 1d ? side : int.Max(1, int.CreateSaturating(double.Round(side * aspect, MidpointRounding.AwayFromZero))), aspect);

    public string Title(CultureInfo culture)
        => this switch {
            Whole => Wording.Write(culture, "Frame.Whole"),
            Crop => Wording.Write(culture, "Frame.Crop"),
            Proportion { Wide: 1, Tall: 1 } => Wording.Write(culture, "Frame.Square"),
            Proportion { Wide: var wide, Tall: var tall } => Wording.Write(culture, "Frame.Ratio", ("wide", wide), ("tall", tall)),
            Paper { Size.Name: var name, Orientation: var orientation } => Wording.Write(culture,
                orientation == SheetOrientation.Portrait ? "Frame.Portrait" : "Frame.Landscape", ("sheet", name)),
        };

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
        => Aspect.Filter(_ => view is { Width: > 0, Height: > 0 }).Map(proportion => UnitRect.Fitted(proportion, new Vector2(view.Width, view.Height)));
}
