using System.Drawing;
using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Viewport.Output;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PageText(Seq<FieldRun> Header, Seq<FieldRun> Footer);

public closed record PageMark {
    public sealed record Text(
        Seq<FieldRun> Runs, (UnitsNet.Length X, UnitsNet.Length Y) Anchor, UnitsNet.Length Height, Rhino.DocObjects.Font Font, Color Fill,
        TextHorizontalAlignment Horizontal, TextVerticalAlignment Vertical) : PageMark {
        public Option<(Color Color, UnitsNet.Length Width)> Outline { get; init; }
        public double Rotation { get; init; }
    }

    public sealed record Line((UnitsNet.Length X, UnitsNet.Length Y) Start, (UnitsNet.Length X, UnitsNet.Length Y) Next, Color Stroke, UnitsNet.Length Width) : PageMark {
        public Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Rest { get; init; }
        public Option<Color> Fill { get; init; }
    }

    public sealed record Image(Bitmap Bitmap, (UnitsNet.Length X, UnitsNet.Length Y) Corner, (UnitsNet.Length Width, UnitsNet.Length Height) Extent) : PageMark {
        public double Rotation { get; init; }
    }

    internal IO<Unit> Draw(PdfPage page)
        => this switch {
            Text text =>
                from words in page.Format(text.Runs)
                let at = page.Placed(text.Anchor)
                let edge = text.Outline.IfNone((Color.Empty, UnitsNet.Length.Zero))
                from drawn in IO.lift(() => page.Pdf.DrawText(page.Number, words, at.X, at.Y, (float)text.Height.DtpPoints.ToDouble(), text.Font, text.Fill, edge.Color,
                    (float)edge.Width.DtpPoints.ToDouble(), (float)double.RadiansToDegrees(text.Rotation), text.Horizontal, text.Vertical))
                select drawn,
            Line line => IO.lift(() => page.Pdf.DrawPolyline(
                page.Number, [page.Placed(line.Start), page.Placed(line.Next), .. line.Rest.Map(page.Placed)], Conversions.Unset(line.Fill), line.Stroke, page.Dots(line.Width))),
            Image image => IO.lift(() => {
                PointF at = page.Placed((image.Corner.X, image.Corner.Y + image.Extent.Height));
                page.Pdf.DrawBitmap(page.Number, image.Bitmap, at.X, at.Y, page.Dots(image.Extent.Width), page.Dots(image.Extent.Height), (float)double.RadiansToDegrees(image.Rotation));
            }),
        };
}

public closed record PdfSource {
    public sealed record Captured(PageSource Source, params Seq<PageMark> Marks) : PdfSource;

    public sealed record Blank(Sheet Sheet, int Density, params Seq<PageMark> Marks) : PdfSource;

    internal IO<Unit> Added(RhinoDoc doc, FilePdf pdf, PageText text, bool layers)
        => this switch {
            Captured { Source: var source, Marks: var marks } => source.Pages(doc).Bind(pages => pages.MapM(page => Printed(pdf, page, text, layers, marks))).Map(static _ => unit).Bracket(),
            Blank { Sheet: var sheet, Density: var density, Marks: var marks } =>
                from extent in IO.lift(() => (Width: Dots(sheet.Extent.Width, density), Height: Dots(sheet.Extent.Height, density)))
                from number in IO.lift(() => pdf.AddPage(extent.Width, extent.Height, density))
                from drawn in new PdfPage(pdf, number, density, extent.Height, runs => FieldFormulas.Format(doc, FieldFormulas.Text(runs))).Draw(marks)
                select drawn,
        };

    private static IO<Unit> Printed(FilePdf pdf, PrintedPage page, PageText text, bool layers, Seq<PageMark> marks)
        => (from settings in page.Decorated(text)
            from grouped in IO.lift(() => ignore(pdf.LayersAsOptionalContentGroups = layers && !settings.RasterMode))
            from number in IO.lift(() => pdf.AddPage(settings))
            from drawn in new PdfPage(pdf, number, settings.Resolution, settings.MediaSize.Height, page.Format).Draw(marks)
            select drawn).Bracket();

    private static int Dots(UnitsNet.Length length, int density) => int.CreateChecked(double.Round(length.Inches.ToDouble() * density, MidpointRounding.ToEven));
}

internal sealed record PdfPage(FilePdf Pdf, int Number, double Dpi, int Height, Func<Seq<FieldRun>, IO<string>> Format) {
    internal PointF Placed((UnitsNet.Length X, UnitsNet.Length Y) point) => new(Dots(point.X), Height - Dots(point.Y));

    internal float Dots(UnitsNet.Length length) => (float)(length.Inches.ToDouble() * Dpi);

    internal IO<Unit> Draw(Seq<PageMark> marks) => marks.MapM(mark => mark.Draw(this)).Map(static _ => unit);
}
