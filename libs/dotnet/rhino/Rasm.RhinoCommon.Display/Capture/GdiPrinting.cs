using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Printing;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Display.Viewport;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.Runtime;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Capture;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("windows")]
internal static partial class GdiPrinting {
    private const float PerInch = (float)PagePrint.PointsPerInch;

    internal static IO<Unit> Print(PrintedPage page, Seq<PageMark> marks, string printer, int copies)
        => marks.MapM(mark => mark is PageMark.Text text ? page.Format(text.Content).Map(words => (Mark: mark, Words: words))
            : IO.pure((Mark: mark, Words: ""))).Bind(worded => page.Settings.Match(
                Some: stated => page.Drawn(stated, settings => Job(page.Ink, worded, printer, copies, settings)),
                None: () => Job(page.Ink, worded, printer, copies, null))).OnMainThread;

    private static IO<Unit> Job(PagePrint print, Seq<(PageMark Mark, string Words)> marks, string printer, int copies, ViewCaptureSettings? layout)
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
               job.PrintPage += (_, sheet) => {
                   Graphics ink = Conversions.Required(sheet.Graphics).ThrowIfFail();
                   _ = Optional(layout).Iter(settings => Background(ink, settings));
                   ink.PageUnit = GraphicsUnit.Point;
                   ink.InterpolationMode = InterpolationMode.HighQualityBicubic;
                   ink.TranslateTransform(-PerInch / 100f * sheet.PageSettings.HardMarginX, -PerInch / 100f * sheet.PageSettings.HardMarginY);
                   _ = marks.Iter(row => Draw(ink, print, row.Mark, row.Words));
               };
               job.Print();
           })
           select printed;

    private static int Hundredths(UnitsNet.Length side) => (int)double.Round(side.Inches.ToDouble() * 100d, MidpointRounding.ToEven);

    // --- [LAYOUTS]

    private static void Background(Graphics printer, ViewCaptureSettings settings) {
        nint info = Interop.NativeNonConstPointer(settings);
        Device(printer, dc => UpdateFromPrinterDC(info, dc, 1));
        printer.PageUnit = GraphicsUnit.Pixel;
        Size size = Size.Ceiling(printer.VisibleClipBounds.Size);
        foreach (PictureTile tile in new PictureTiles(4_096) { Border = 0 }.Of(size).ThrowIfFail().AsSpan()) {
            Rectangle area = tile.Area;
            using Bitmap bitmap = new(area.Width, area.Height, PixelFormat.Format32bppRgb);
            bitmap.SetResolution(printer.DpiX, printer.DpiY);
            using (Graphics surface = Graphics.FromImage(bitmap)) {
                surface.Clear(Color.White);
                Device(surface, dc => {
                    _ = Fault.Unless(SetViewportOrgEx(dc, -area.X, -area.Y, 0) != 0 && DrawWithGDI(info, dc, 0, 1) != 0,
                        RhinoReason.Declined, area).ThrowIfFail();
                    _ = Fault.Unless((string.IsNullOrEmpty(settings.HeaderText) && string.IsNullOrEmpty(settings.FooterText))
                        || DrawHeaderAndFooter(info, dc) != 0, RhinoReason.Declined, area).ThrowIfFail();
                });
            }
            printer.DrawImageUnscaled(bitmap, area.Location);
        }
        GC.KeepAlive(settings);
    }

    private static void Device(Graphics graphics, Action<nint> draw) {
        nint dc = graphics.GetHdc();
        try {
            draw(dc);
        } finally {
            graphics.ReleaseHdc(dc);
        }
    }

    [LibraryImport("gdi32")]
    private static partial int SetViewportOrgEx(nint dc, int x, int y, nint previous);

    [LibraryImport("RhinoCore.dll", EntryPoint = "?UpdateFromPrinterDC@CRhinoPrintInfo@@QEAAXPEAUHDC__@@_N@Z")]
    private static partial void UpdateFromPrinterDC(nint info, nint dc, byte maintainMargins);

    [LibraryImport("RhinoCore.dll", EntryPoint = "?DrawWithGDI@CRhinoPrintInfo@@QEBA_NPEAUHDC__@@PEBVCDisplayPipelineAttributes@@_N@Z")]
    private static partial byte DrawWithGDI(nint info, nint dc, nint attributes, byte printing);

    [LibraryImport("RhinoCore.dll", EntryPoint = "?DrawHeaderAndFooter@CRhinoPrintInfo@@QEBA_NPEAUHDC__@@@Z")]
    private static partial byte DrawHeaderAndFooter(nint info, nint dc);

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

        PointF Placed((UnitsNet.Length X, UnitsNet.Length Y) at) => print.At(at, PerInch);

        float Across(UnitsNet.Length length) => print.Across(length, PerInch);

        float Up(UnitsNet.Length length) => print.Up(length, PerInch);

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
