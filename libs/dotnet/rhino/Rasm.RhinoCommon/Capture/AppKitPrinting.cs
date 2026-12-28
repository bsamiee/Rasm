using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Foundation;
using PdfKit;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using SuperLinq;

namespace Rasm.RhinoCommon.Capture;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal static class AppKitPrinting {
    internal static IO<Unit> Print(byte[] sheets, string printer, int copies)
        => (from chosen in IO.lift(() => Conversions.Required(NSPrinter.PrinterWithName(printer), subject: printer))
            from data in use(() => NSData.FromArray(sheets))
            from document in use(() => new PdfDocument(data))
            from pages in Calls.Many(() => Enumerable.Range(0, (int)document.PageCount).Select(index => document.GetPage(index)))
            let runs = toSeq(pages.GroupAdjacent(static page => page.GetBoundsForBox(PdfDisplayBox.Media).Size)).Strict()
            from printed in Printers.Collated(runs, copies, (run, each) => Job(toSeq(run).Strict(), run.Key, chosen, each).Bracket())
            select printed).Bracket().OnMainThread;

    private static IO<Unit> Job(Seq<PdfPage> pages, CGSize paper, NSPrinter printer, int copies)
        => from sheets in use(static () => new PdfDocument())
           from filled in pages.Map((page, index) => (Page: page, Index: index)).IterM(row =>
               Calls.Of(() => row.Page.Copy(zone: null) as PdfPage).Bind(copy => IO.lift(() => sheets.InsertPage(copy, row.Index))))
           from info in use(static () => new NSPrintInfo())
           from stated in IO.lift(() => {
               info.Printer = printer;
               info.PaperSize = new CGSize(NFloat.Min(paper.Width, paper.Height), NFloat.Max(paper.Width, paper.Height));
               info.Orientation = paper.Width > paper.Height ? NSPrintingOrientation.Landscape : NSPrintingOrientation.Portrait;
               (info.LeftMargin, info.TopMargin, info.RightMargin, info.BottomMargin) = (0, 0, 0, 0);
               info.GetPrintSettings().Copies = uint.CreateChecked(copies);
               info.UpdateFromPMPrintSettings();
           })
           from job in Calls.Of(() => sheets.GetPrintOperation(info, PdfPrintScalingMode.None, doRotate: true))
           from printed in Calls.Accepted(() => {
               (job.ShowsPrintPanel, job.ShowsProgressPanel) = (false, false);
               return job.RunOperation();
           })
           select printed;
}
