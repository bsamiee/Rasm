using System.Drawing;
using System.Runtime.Versioning;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.Display;
using Rhino.FileIO;
using Rhino.Runtime;
using SuperLinq;

namespace Rasm.RhinoCommon.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PrinterMargins(UnitsNet.Length Left, UnitsNet.Length Top, UnitsNet.Length Right, UnitsNet.Length Bottom) {
    public static PrinterMargins None { get; } = new(UnitsNet.Length.Zero, UnitsNet.Length.Zero, UnitsNet.Length.Zero, UnitsNet.Length.Zero);
}

public sealed record PrintPaper(UnitsNet.Length Width, UnitsNet.Length Height) {
    public PrinterMargins Margins { get; init; } = PrinterMargins.None;

    public SheetBounds Printable => new(Margins.Left, Margins.Bottom, Width - Margins.Right, Height - Margins.Top);

    public static PrintPaper Of(Sheet sheet) => new(sheet.Extent.Width, sheet.Extent.Height);
}

public sealed record PrinterForm(string Name, UnitsNet.Length Width, UnitsNet.Length Height, HashMap<SheetOrientation, PrinterMargins> Margins) {
    public Option<PrintPaper> Paper(SheetOrientation orientation)
        => Margins.Find(orientation).Map(margins => orientation.Map(portrait: new PrintPaper(Width, Height), landscape: new PrintPaper(Height, Width)) with { Margins = margins });

    public Option<PrintPaper> Turned((UnitsNet.Length Width, UnitsNet.Length Height) page)
        => toSeq(SheetOrientation.Items).Choose(Paper).Find(paper => paper.Width > paper.Height == page.Width > page.Height);
}

public sealed record PrinterStretch {
    private PrinterStretch(double horizontal, double vertical) => (Horizontal, Vertical) = (horizontal, vertical);

    public static PrinterStretch None { get; } = new(1d, 1d);

    public double Horizontal { get; }
    public double Vertical { get; }

    public static Fin<PrinterStretch> Measured((UnitsNet.Length Width, UnitsNet.Length Height) stated, (UnitsNet.Length Width, UnitsNet.Length Height) measured)
        => Fault.Unless(Seq(stated.Width, stated.Height, measured.Width, measured.Height).ForAll(static side => side > UnitsNet.Length.Zero),
                RhinoReason.OutOfRange, (stated, measured))
            .Map(_ => new PrinterStretch((stated.Width / measured.Width).ToDouble(), (stated.Height / measured.Height).ToDouble()));
}

public sealed record PageTile(ViewCaptureSettings Page, Rectangle Area) {
    public Option<Guid> Mode { get; init; }

    public unsafe IO<T> Read<T>(Func<PixelView, T> read)
        => IO.lift(() => PixelView.Read(this, read, rows => Native.Sent(Mode, mode =>
            HostNative.rhino_print_tile_read((CRhinoPrintInfo*)Interop.NativeNonConstPointer(Page), mode, Area, *rows)), Page)).OnMainThread;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Printers {

    // --- [CAPABILITIES]

    public static IO<Seq<string>> Names => IO.lift(static () => Conversions.Rows(HostUtils.GetPrinterNames()));

    public static IO<Seq<PrinterForm>> Forms(string printer)
        => IO.lift(() => Conversions.Rows(HostUtils.GetPrinterFormNames(printer)).Choose(form =>
                from size in Conversions.Present(HostUtils.GetPrinterFormSize(printer, form, out double width, out double height), (Width: width, Height: height))
                select new PrinterForm(form, Millimeters(size.Width), Millimeters(size.Height), toHashMap(toSeq(SheetOrientation.Items).Choose(orientation => Conversions.Present(
                    HostUtils.GetPrinterFormMargins(printer, form, orientation.Map(portrait: true, landscape: false),
                        out double left, out double top, out double right, out double bottom),
                    (orientation, new PrinterMargins(Millimeters(left), Millimeters(top), Millimeters(right), Millimeters(bottom))))))))
            .Strict());

    public static IO<(double Horizontal, double Vertical)> Resolution(string printer)
        => IO.lift(() => {
            double horizontal = HostUtils.GetPrinterDPI(printer, horizontal: true);
            double vertical = HostUtils.GetPrinterDPI(printer, horizontal: false);
            return Fault.Unless(horizontal is > 0d and < double.PositiveInfinity && vertical is > 0d and < double.PositiveInfinity,
                RhinoReason.Declined, (printer, horizontal, vertical)).Map(_ => (Horizontal: horizontal, Vertical: vertical));
        });

    private static UnitsNet.Length Millimeters(double value) => UnitsNet.Length.FromMillimeters(Quantities.Exact(value));

    // --- [PRINTING]

    public static IO<Unit> Print(RhinoDoc doc, IterableNE<PdfSource> pages, PageText text, string printer, int copies = 1) {
        Seq<PdfSource> listed = toSeq(pages.AsEnumerable()).Strict();
        Seq<PdfSource.Blank> blank = listed.Choose(static page => Optional(page as PdfSource.Blank)).Strict();
        return (IO.lift(Fault.Unless(copies > 0, RhinoReason.OutOfRange, copies))
            >> (OperatingSystem.IsMacOS() ? Finished(doc, pages, text, printer, copies)
                : OperatingSystem.IsWindows() && blank.Count == listed.Count ? GdiPrinting.Print(doc, blank, printer, copies)
                : Hosted(doc, pages, text, printer, copies))).Bracket();
    }

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Finished(RhinoDoc doc, IterableNE<PdfSource> pages, PageText text, string printer, int copies)
        => from ink in use(static () => new MemoryStream())
           from drawn in PdfSource.Written(doc, new CaptureOutput.Pdf(pages, text), ink)
           from printed in AppKitPrinting.Print(ink.ToArray(), printer, copies)
           select printed;

    private static IO<Unit> Hosted(RhinoDoc doc, IterableNE<PdfSource> pages, PageText text, string printer, int copies)
        => from planned in pages.MapM(page => page switch {
            PdfSource.Captured { Source: var source, Marks.IsEmpty: true } => source.Pages(doc),
            PdfSource.Captured or PdfSource.Blank => IO.fail<Seq<PrintedPage>>(Fault.Of(RhinoReason.Unsupported, nameof(PageMark))),
        })
           let sheets = planned.Flatten().Strict()
           from present in IO.lift(Fault.Unless(!sheets.IsEmpty, RhinoReason.Missing, printer))
           let runs = toSeq(sheets.Segment(static (sheet, before, _) => sheet.Print.Map(static print => print.Paper) != before.Print.Map(static print => print.Paper)
               || Seq(sheet, before).Exists(static either => either.Print.Exists(static print => !print.Scale.IsFull)))).Map(static run => toSeq(run)).Strict()
           from printed in Collated(runs, copies, (run, each) => Sent(run, [], text, printer, each).Bracket())
           select printed;

    private static IO<Unit> Sent(Seq<PrintedPage> sheets, Seq<ViewCaptureSettings> ready, PageText text, string printer, int copies)
        => sheets.Head.Match(
            Some: sheet => sheet.Drawn(settings => Sent(sheets.Tail, ready.Add(settings), text, printer, copies), text),
            None: () => Calls.Accepted(() => ViewCapture.SendToPrinter(printer, [.. ready], copies)).OnMainThread);

    internal static IO<Unit> Collated<T>(Seq<T> runs, int copies, Func<T, int, IO<Unit>> job)
        => runs.Count is 1 ? job(runs[0], copies) : toSeq(Range(0, copies)).IterM(_ => runs.IterM(run => job(run, 1)));

    // --- [FORMS]

    public static IO<T> WithCustomPages<T>(Seq<PrintedPageDefinition> pages, IO<T> write)
        => pages.IsEmpty ? write : Scopes.Acquired(
            IO.lift(() => {
                PrintedPageDefinition[] prior = FilePdf.GetCustomPages();
                PrintedPageDefinition[] combined = [.. prior, .. pages];
                HashSet<((string Description, double Width, double Height, UnitSystem Units), int)> added =
                    toHashSet(combined.IndexBy(Stated).Skip(prior.Length).Select(static row => (Stated(row.item), row.index)));
                FilePdf.SetCustomPages(combined);
                return added;
            }).OnMainThread,
            added => IO.lift(() => FilePdf.SetCustomPages(FilePdf.GetCustomPages().IndexBy(Stated)
                .Where(row => !added.Contains((Stated(row.item), row.index))).Select(static row => row.item))).OnMainThread)
            .Bind(_ => write).Bracket();

    private static (string Description, double Width, double Height, UnitSystem Units) Stated(PrintedPageDefinition page)
        => (Conversions.Unset(Optional(page.Description)), page.Width, page.Height, page.Units);
}
