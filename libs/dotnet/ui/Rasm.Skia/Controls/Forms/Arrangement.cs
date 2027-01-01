using Rasm.Editing.Values;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Forms;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class FramePolicy {
    public static readonly FramePolicy Adaptive = new();
    public static readonly FramePolicy Preserved = new();
    public static readonly FramePolicy PinnedChosen = new();
}

public closed record Arrangement {
    public sealed record Form : Arrangement;
    public sealed record Line : Arrangement;
    public sealed record Icons : Arrangement;

    public sealed record List : Arrangement {
        public Sizing Height { get; init; } = Sizing.Content;
        public Sizing RowHeight { get; init; } = Sizing.Content;
        public bool Compact { get; init; }
        public bool ScrollChosenIntoView { get; init; }
        public bool ExpandSelection { get; init; }
        public Option<BoxSizing> Thumbnail { get; init; }
        public bool Separators { get; init; }
    }

    public sealed record Table : Arrangement;

    public sealed record Frames : Arrangement {
        private readonly Option<FramePolicy> _widths;
        private readonly Option<ImageFit> _comparisonFit;

        public Sizing Height { get; init; } = Sizing.Content;
        public Sizing Rest { get; init; } = Sizing.Content;
        public FramePolicy Widths { get => _widths.IfNone(FramePolicy.Adaptive); init => _widths = value; }
        public ImageFit ComparisonFit { get => _comparisonFit.IfNone(ImageFit.Cover); init => _comparisonFit = value; }
        public Option<StyleLength> Chosen { get; init; }
        public Option<StyleLength> Hovered { get; init; }
        public Seq<StyleLength> Neighbours { get; init; }
        public Option<StyleLength> Magnified { get; init; }
        public Option<StyleLength> Spacing { get; init; }
        public Option<StyleLength> DenseGap { get; init; }
        public Option<StyleLength> CaptionMin { get; init; }
        public UnitPoint CaptionAlignment { get; init; } = UnitPoint.Bottom;
        public FootprintPolicy Footprint { get; init; } = FootprintPolicy.Default;

        public Option<(StyleLength BelowWidth, StyleLength BelowHeight, Frames Compact)> Compact {
            get => field.Map(inner => (inner.BelowWidth, inner.BelowHeight, inner.Compact with {
                Footprint = inner.Compact.Footprint.Inherit(Footprint),
                Widths = inner.Compact._widths.IfNone(Widths),
                ComparisonFit = inner.Compact._comparisonFit.IfNone(ComparisonFit),
            }));
            init;
        }
    }

    public sealed record Sheets(SKMatrix Tilt, StyleLength Width, Factor Aspect, Sizing Pitch) : Arrangement {
        public Fraction WidthShare { get; init; } = Fraction.MaxValue;
        public Option<StyleLength> Rise { get; init; }
        public Option<Side> Callout { get; init; }
        public StyleLength CalloutWidth { get; init; } = new() { Controls = 7f };
        public Option<Side> CompactCallout { get; init; } = Side.Bottom;
        public FootprintPolicy Footprint { get; init; } = FootprintPolicy.Default;
    }

    public sealed record Sentence : Arrangement {
        public Option<string> Separator { get; init; }
        public Option<string> End { get; init; }
        public Option<TypeRole> Role { get; init; }
    }

    public sealed record Gallery : Arrangement {
        public bool FillOdd { get; init; } = true;
        public UnitPoint CaptionAlignment { get; init; } = UnitPoint.Bottom;
        public Sizing Tile { get; init; } = Sizing.Content;
        public Option<Func<int, StyleLength>> RowHeight { get; init; }
        public Option<StyleLength> Spacing { get; init; }
        public Option<(StyleLength Height, Factor Aspect, StyleLength Caption)> Fit { get; init; }
        public FootprintPolicy Footprint { get; init; } = FootprintPolicy.Default;
    }

    public sealed record Tabs : Arrangement {
        public PhysicalAxis Axis { get; init; } = PhysicalAxis.Horizontal;
        public LabelPresentation Labels { get; init; } = LabelPresentation.Adaptive;
    }
}
