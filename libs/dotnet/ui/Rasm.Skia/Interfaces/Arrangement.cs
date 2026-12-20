using Rasm.Skia.Editing.Values;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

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

    public sealed record Outline : Arrangement;

    public sealed record Table : Arrangement;

    public sealed record Frames : Arrangement {
        public Sizing Height { get; init; } = Sizing.Content;
        public Sizing Rest { get; init; } = Sizing.Content;
        public bool PreserveWidths { get; init; }
        public Option<Metric> Chosen { get; init; }
        public Option<Metric> Hovered { get; init; }
        public Seq<Metric> Neighbours { get; init; }
        public Option<Metric> Magnified { get; init; }
        public Option<Metric> Spacing { get; init; }
        public Option<Metric> DenseGap { get; init; }
        public Option<Metric> CaptionMin { get; init; }
        public UnitPoint CaptionAlignment { get; init; } = UnitPoint.Bottom;
        public Option<(Metric BelowWidth, Metric BelowHeight, Frames Compact)> Compact { get; init; }
        public FootprintPolicy Footprint { get; init; } = new FootprintPolicy.Exact();

    }
    public sealed record Sheets(SKMatrix Tilt, Metric Width, Factor Aspect, Limits Pitch) : Arrangement {
        public Fraction WidthShare { get; init; } = Fraction.MaxValue;
        public Option<Metric> Rise { get; init; }
        public Option<Side> Callout { get; init; }
    }

    public sealed record Sentence : Arrangement {
        public Option<string> Separator { get; init; }
        public Option<string> End { get; init; }
        public Option<TypeRole> Role { get; init; }
    }

    public sealed record Gallery : Arrangement {
        public bool FillOdd { get; init; } = true;
        public Sizing Tile { get; init; } = Sizing.Content;
        public Option<Func<int, Metric>> RowHeight { get; init; }
        public Option<Metric> Spacing { get; init; }
        public Option<(Metric Height, Factor Aspect, Metric Caption)> Fit { get; init; }
        public FootprintPolicy Footprint { get; init; } = new FootprintPolicy.Exact();

    }

    public sealed record Tabs : Arrangement;
}
