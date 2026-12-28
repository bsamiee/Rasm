using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PageText(Option<FieldText> Header = default, Option<FieldText> Footer = default);

public closed record PageMark {
    public sealed record Text(
        FieldText Content, (UnitsNet.Length X, UnitsNet.Length Y) Anchor, UnitsNet.Length Height, Rhino.DocObjects.Font Font, Color Fill,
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

    internal IO<Unit> Draw(MarkedPage page)
        => this switch {
            Text text =>
                from words in page.Format(text.Content)
                let at = page.Placed(text.Anchor)
                let edge = text.Outline.IfNone((Color.Empty, UnitsNet.Length.Zero))
                from drawn in IO.lift(() => page.Pdf.DrawText(page.Number, words, at.X, at.Y, page.Points(text.Height), text.Font, text.Fill, edge.Color,
                    page.Points(edge.Width), (float)double.RadiansToDegrees(text.Rotation), text.Horizontal, text.Vertical))
                select drawn,
            Line { Rest.IsEmpty: true, Fill.IsNone: true } line => IO.lift(() => page.Pdf.DrawLine(
                page.Number, page.Placed(line.Start), page.Placed(line.Next), line.Stroke, page.Dots(line.Width).Height)),
            Line line => IO.lift(() => page.Pdf.DrawPolyline(
                page.Number, [page.Placed(line.Start), page.Placed(line.Next), .. line.Rest.Map(page.Placed)], Conversions.Unset(line.Fill), line.Stroke, page.Dots(line.Width).Height)),
            Image image => IO.lift(() => {
                PointF at = page.Placed((image.Corner.X, image.Corner.Y + image.Extent.Height));
                page.Pdf.DrawBitmap(page.Number, image.Bitmap, at.X, at.Y,
                    page.Dots(image.Extent.Width).Width, page.Dots(image.Extent.Height).Height, (float)double.RadiansToDegrees(image.Rotation));
            }),
        };
}

public closed record PdfSource {
    public sealed record Captured(PageSource Source, params Seq<PageMark> Marks) : PdfSource;

    public sealed record Blank(PagePrint Print, params Seq<PageMark> Marks) : PdfSource;

    internal static IO<Unit> Written(RhinoDoc doc, CaptureOutput.Pdf output, Stream stream)
        => (from file in Calls.Of(static () => FilePdf.Create())
            from added in output.Pages.IterM(page => page.Added(doc, file, output))
            from written in IO.lift(() => file.Write(stream))
            select written).OnMainThread;

    private IO<Unit> Added(RhinoDoc doc, FilePdf pdf, CaptureOutput.Pdf output)
        => this switch {
            Captured { Source: var source, Marks: var marks } => source.Pages(doc).Bind(pages =>
                pages.IterM(page => page.Drawn(settings =>
                    from added in IO.lift(() => {
                        pdf.LayersAsOptionalContentGroups = output.Layers && !settings.RasterMode;
                        return new MarkedPage(pdf, pdf.AddPage(settings), settings.Resolution, settings.MediaSize.Height, page.Format, page.Print);
                    })
                    from drawn in added.Draw(marks)
                    select drawn, output.Text).Bracket())).Bracket(),
            Blank { Print: var print, Marks: var marks } =>
                from density in IO.lift(() => int.CreateChecked(double.Ceiling(print.Density)))
                from size in IO.lift(CaptureRequest.Pixels(print.Paper.Width.Inches.ToDouble(), print.Paper.Height.Inches.ToDouble(), density, MidpointRounding.ToEven))
                from added in IO.lift(() => {
                    pdf.LayersAsOptionalContentGroups = output.Layers;
                    return new MarkedPage(pdf, pdf.AddPage(size.Width, size.Height, density), density, size.Height, text => FieldText.Format(doc, text), print);
                })
                from drawn in added.Draw(marks)
                select drawn,
        };
}

internal sealed record MarkedPage(FilePdf Pdf, int Number, double Dpi, int Height, Func<string, IO<string>> Format, Option<PagePrint> Print) {
    private readonly (double Across, double Up) _reduction = Print.Map(static print => print.Reduction).IfNone((1d, 1d));

    internal PointF Placed((UnitsNet.Length X, UnitsNet.Length Y) point) {
        (UnitsNet.Length x, UnitsNet.Length y) = Print.Map(print => print.Inked(point)).IfNone(point);
        return new((float)(x.Inches.ToDouble() * Dpi), (float)(Height - y.Inches.ToDouble() * Dpi));
    }

    internal SizeF Dots(UnitsNet.Length length) => new((float)(length.Inches.ToDouble() * Dpi * _reduction.Across), (float)(length.Inches.ToDouble() * Dpi * _reduction.Up));

    internal float Points(UnitsNet.Length length) => (float)(length.DtpPoints.ToDouble() * _reduction.Up);

    internal IO<Unit> Draw(Seq<PageMark> marks) => IO.lift(Fault.Unless(Number >= 0, RhinoReason.Declined, nameof(FilePdf.AddPage))) >> marks.IterM(mark => mark.Draw(this));
}
