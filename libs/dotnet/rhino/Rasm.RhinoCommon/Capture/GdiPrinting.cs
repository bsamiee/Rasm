using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Printing;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Capture;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("windows")]
internal static class GdiPrinting {
    private const float PerInch = 72f;

    internal static IO<Unit> Print(RhinoDoc doc, Seq<PdfSource.Blank> pages, string printer, int copies)
        => from worded in pages.MapM(page => page.Marks.MapM(mark => mark is PageMark.Text text
               ? FieldText.Format(doc, text.Content).Map(words => (Mark: mark, Words: words)) : IO.pure((Mark: mark, Words: ""))).Map(marks => (page.Print, Marks: marks)))
           from printed in Printers.Collated(worded, copies, (page, each) => Job(page.Print, page.Marks, printer, each).Bracket())
           select printed;

    private static IO<Unit> Job(PagePrint print, Seq<(PageMark Mark, string Words)> marks, string printer, int copies)
        => from job in use(static () => new PrintDocument { PrintController = new StandardPrintController() })
           from present in IO.lift(() => {
               (job.PrinterSettings.PrinterName, job.PrinterSettings.Copies) = (printer, short.CreateChecked(copies));
               return Fault.Unless(job.PrinterSettings.IsValid, RhinoReason.Missing, printer);
           })
           from printed in IO.lift(() => {
               (int across, int up) = (Hundredths(print.Paper.Width), Hundredths(print.Paper.Height));
               (int narrow, int tall) = (int.Min(across, up), int.Max(across, up));
               job.DefaultPageSettings.PaperSize = toSeq(job.PrinterSettings.PaperSizes.Cast<PaperSize>()).Find(size => int.Abs(size.Width - narrow) <= 2 && int.Abs(size.Height - tall) <= 2)
                   .IfNone(() => new PaperSize(nameof(PrintPaper), narrow, tall));
               job.DefaultPageSettings.Landscape = across > up;
               job.PrintPage += (_, sheet) => ignore(Optional(sheet.Graphics).Iter(ink => {
                   ink.PageUnit = GraphicsUnit.Point;
                   ink.InterpolationMode = InterpolationMode.HighQualityBicubic;
                   ink.TranslateTransform(-PerInch / 100f * sheet.PageSettings.HardMarginX, -PerInch / 100f * sheet.PageSettings.HardMarginY);
                   _ = marks.Iter(row => Draw(ink, print, row.Mark, row.Words));
               }));
               job.Print();
           })
           select printed;

    private static int Hundredths(UnitsNet.Length side) => (int)double.Round(side.Inches.ToDouble() * 100d);

    // --- [MARKS]

    private static Unit Draw(Graphics ink, PagePrint print, PageMark mark, string words) {
        return mark switch {
            PageMark.Text text => Turned(Placed(text.Anchor), text.Rotation, () => {
                FontStyle style = (text.Font.Bold ? FontStyle.Bold : FontStyle.Regular) | (text.Font.Italic ? FontStyle.Italic : FontStyle.Regular);
                using FontFamily family = new(text.Font.FamilyName);
                using StringFormat format = new(StringFormat.GenericTypographic) {
                    Alignment = text.Horizontal switch { TextHorizontalAlignment.Center => StringAlignment.Center, TextHorizontalAlignment.Right => StringAlignment.Far, _ => StringAlignment.Near },
                    LineAlignment = text.Vertical switch {
                        TextVerticalAlignment.Top or TextVerticalAlignment.MiddleOfTop or TextVerticalAlignment.BottomOfTop => StringAlignment.Near,
                        TextVerticalAlignment.Middle => StringAlignment.Center,
                        _ => StringAlignment.Far,
                    },
                };
                using GraphicsPath letters = new();
                letters.AddString(words, family, (int)style, Up(text.Height), PointF.Empty, format);
                using SolidBrush fill = new(text.Fill);
                ink.FillPath(fill, letters);
                _ = text.Outline.Iter(edge => {
                    using Pen pen = new(edge.Color, Up(edge.Width));
                    ink.DrawPath(pen, letters);
                });
            }),
            PageMark.Line line => fun(() => {
                PointF[] points = [Placed(line.Start), Placed(line.Next), .. line.Rest.Map(Placed)];
                _ = line.Fill.Iter(color => {
                    using SolidBrush fill = new(color);
                    ink.FillPolygon(fill, points);
                });
                using Pen pen = new(line.Stroke, Up(line.Width));
                ink.DrawLines(pen, points);
            })(),
            PageMark.Image image => Turned(Placed((image.Corner.X, image.Corner.Y + image.Extent.Height)), image.Rotation, () => ink.DrawImage(image.Bitmap, new RectangleF(0f, 0f, Across(image.Extent.Width), Up(image.Extent.Height)))),
        };

        PointF Placed((UnitsNet.Length X, UnitsNet.Length Y) at) {
            (UnitsNet.Length x, UnitsNet.Length y) = print.Inked(at);
            return new((float)x.Inches.ToDouble() * PerInch, (float)(print.Paper.Height - y).Inches.ToDouble() * PerInch);
        }

        float Across(UnitsNet.Length length) => (float)(length.Inches.ToDouble() * print.Reduction.Across) * PerInch;

        float Up(UnitsNet.Length length) => (float)(length.Inches.ToDouble() * print.Reduction.Up) * PerInch;

        Unit Turned(PointF at, double rotation, Action draw) {
            GraphicsState held = ink.Save();
            ink.TranslateTransform(at.X, at.Y);
            ink.RotateTransform((float)-double.RadiansToDegrees(rotation));
            draw();
            ink.Restore(held);
            return unit;
        }
    }
}
