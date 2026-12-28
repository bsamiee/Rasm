using System.Drawing;
using Rasm.Drafting.Scales;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino.Display;

namespace Rasm.RhinoCommon.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PagePrint {
    private PagePrint((UnitsNet.Length Width, UnitsNet.Length Height) page, PrintPaper paper, DrawingScale scale, double density, Size media)
        => (Page, Paper, Scale, Density, Media) = (page, paper, scale, density, media);

    public (UnitsNet.Length Width, UnitsNet.Length Height) Page { get; }
    public PrintPaper Paper { get; }
    public DrawingScale Scale { get; init; }
    public double Density { get; }
    public Size Media { get; }
    public PrinterStretch Stretch { get; init; } = PrinterStretch.None;

    public static Fin<PagePrint> Validated((UnitsNet.Length Width, UnitsNet.Length Height) page, PrintPaper paper, DrawingScale scale, double density)
        => from sized in Fault.Unless(page.Width > UnitsNet.Length.Zero && page.Height > UnitsNet.Length.Zero, RhinoReason.OutOfRange, page)
           from printable in Fault.Unless(paper.Printable.Width > UnitsNet.Length.Zero && paper.Printable.Height > UnitsNet.Length.Zero, RhinoReason.OutOfRange, paper)
           from media in CaptureRequest.Pixels(paper.Width.Inches.ToDouble(), paper.Height.Inches.ToDouble(), density, MidpointRounding.ToEven)
           select new PagePrint(page, paper, scale, density, media);

    // --- [PAPER]

    private (UnitsNet.Length X, UnitsNet.Length Y) Corner
        => ((Paper.Width - Scale.ToPaper(Page.Width)) / 2, (Paper.Height - Scale.ToPaper(Page.Height)) / 2);

    public SheetBounds Extent => OnPaper(new SheetBounds(UnitsNet.Length.Zero, UnitsNet.Length.Zero, Page.Width, Page.Height));

    public SheetBounds OnPaper(SheetBounds area) {
        (UnitsNet.Length x, UnitsNet.Length y) = Corner;
        return new(x + Scale.ToPaper(area.Left), y + Scale.ToPaper(area.Bottom), x + Scale.ToPaper(area.Right), y + Scale.ToPaper(area.Top));
    }

    public bool Keeps(SheetBounds area) {
        SheetBounds placed = OnPaper(area);
        SheetBounds reached = Paper.Printable.Inset(UnitsNet.Length.FromInches(-0.5d / Density));
        return placed.Left >= reached.Left && placed.Bottom >= reached.Bottom && placed.Right <= reached.Right && placed.Top <= reached.Top;
    }

    public Option<PagePrint> Fitted(ScaleSeries series, SheetBounds area)
        => toSeq(series.Members.OrderDescending()).Map(scale => this with { Scale = scale }).Find(print => print.Keeps(area));

    public UnitsNet.Length Dot(DrawingScale detail) => detail.Compose(Scale).ToModel(UnitsNet.Length.FromInches(1d / Density));

    // --- [CAPTURE]

    public CaptureRequest Request {
        get {
            (UnitsNet.Length x, UnitsNet.Length y) = Corner;
            return new(Density,
                CaptureRequest.Margins(Paper.Margins),
                CaptureRequest.Scaled(Scale),
                CaptureRequest.Offset(ViewCaptureSettings.AnchorLocation.LowerLeft, fromMargin: false,
                    x + Scale.ToPaper(Paper.Margins.Left), y + Scale.ToPaper(Paper.Margins.Bottom)),
                Step.Write<ViewCaptureSettings>(settings => IO.lift(() => {
                    double ratio = Scale.PaperPerModel;
                    settings.WireThicknessScale = ratio;
                    settings.PointSizeMillimeters *= ratio;
                    settings.ArrowheadSizeMillimeters *= ratio;
                    settings.TextDotPointSize *= ratio;
                    settings.MatchLinetypePatternDefinition = Scale.IsFull;
                    (settings.HorizontalScale, settings.VerticalScale) = (Stretch.Horizontal, Stretch.Vertical);
                }))) { Media = Media };
        }
    }
}
