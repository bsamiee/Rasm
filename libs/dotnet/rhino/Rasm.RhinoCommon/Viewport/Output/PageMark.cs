using System.Drawing;
using Rasm.Drafting;
using Rasm.RhinoCommon.Documents;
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
            Line { Rest.IsEmpty: true, Fill.IsNone: true } line => IO.lift(() => page.Pdf.DrawLine(
                page.Number, page.Placed(line.Start), page.Placed(line.Next), line.Stroke, page.Dots(line.Width))),
            Line line => IO.lift(() => page.Pdf.DrawPolyline(
                page.Number, [page.Placed(line.Start), page.Placed(line.Next), .. line.Rest.Map(page.Placed)], Conversions.Unset(line.Fill), line.Stroke, page.Dots(line.Width))),
            Image image => IO.lift(() => {
                PointF at = page.Placed((image.Corner.X, image.Corner.Y + image.Extent.Height));
                page.Pdf.DrawBitmap(page.Number, image.Bitmap, at.X, at.Y,
                    page.Dots(image.Extent.Width), page.Dots(image.Extent.Height), (float)double.RadiansToDegrees(image.Rotation));
            }),
        };
}

public closed record PdfSource {
    public sealed record Captured(PageSource Source, params Seq<PageMark> Marks) : PdfSource;

    public sealed record Blank(Sheet Sheet, int Density, params Seq<PageMark> Marks) : PdfSource;

    internal IO<Unit> Added(RhinoDoc doc, FilePdf pdf, CaptureOutput.Pdf output)
        => this switch {
            Captured { Source: var source, Marks: var marks } => source.Pages(doc).Bind(pages =>
                pages.MapM(page => (from settings in page.Decorated(output.Text)
                                    from added in IO.lift(() => {
                                        pdf.LayersAsOptionalContentGroups = output.Layers && !settings.RasterMode;
                                        return new PdfPage(pdf, pdf.AddPage(settings), settings.Resolution, settings.MediaSize.Height, page.Format);
                                    })
                                    from drawn in added.Draw(marks)
                                    select drawn).Bracket())).Map(unit).Bracket(),
            Blank { Sheet: var sheet, Density: var density, Marks: var marks } =>
                from extent in IO.lift(() => sheet.Extent)
                from size in IO.lift(CaptureRequest.Pixels(extent.Width.Inches.ToDouble(), extent.Height.Inches.ToDouble(), density, MidpointRounding.ToEven))
                from added in IO.lift(() => {
                    pdf.LayersAsOptionalContentGroups = output.Layers;
                    return new PdfPage(pdf, pdf.AddPage(size.Width, size.Height, density), density, size.Height, runs => FieldFormulas.Format(doc, FieldFormulas.Text(runs)));
                })
                from drawn in added.Draw(marks)
                select drawn,
        };
}

internal sealed record PdfPage(FilePdf Pdf, int Number, double Dpi, int Height, Func<Seq<FieldRun>, IO<string>> Format) {
    internal PointF Placed((UnitsNet.Length X, UnitsNet.Length Y) point) => new(Dots(point.X), Height - Dots(point.Y));

    internal float Dots(UnitsNet.Length length) => (float)(length.Inches.ToDouble() * Dpi);

    internal IO<Unit> Draw(Seq<PageMark> marks)
        => IO.lift(Fault.Unless(Number >= 0, RhinoReason.Declined, nameof(FilePdf.AddPage))).Bind(_ => marks.MapM(mark => mark.Draw(this))).Map(unit);
}
