using System.ComponentModel;
using System.Runtime.Versioning;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.FileIO;
using Rhino.Runtime;
using SuperLinq;

namespace Rasm.RhinoCommon.Display.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A printer of this machine by its name, with the papers it takes and what is printed on it")]
public sealed record Printer(string Name) {
    public int Copies { get; init; } = 1;

    public static IO<Seq<Printer>> Installed => IO.lift(static () => Conversions.Rows(HostUtils.GetPrinterNames()).Map(static name => new Printer(name)).Strict());

    [Description("Each paper upright and turned, with the part the printer reaches")]
    public IO<Seq<PrintPaper>> Papers
        => IO.lift(() => Conversions.Rows(HostUtils.GetPrinterFormNames(Name)).Bind(form => toSeq(SheetOrientation.Items).Choose(turned =>
            HostUtils.GetPrinterFormSize(Name, form, out double width, out double height)
                && HostUtils.GetPrinterFormMargins(Name, form, turned.Map(portrait: true, landscape: false), out double left, out double top, out double right, out double bottom)
                ? Some(Reached(turned.Map(portrait: new PrintPaper(Millimeters(width), Millimeters(height)), landscape: new PrintPaper(Millimeters(height), Millimeters(width))) with { Form = form },
                    Millimeters(left), Millimeters(top), Millimeters(right), Millimeters(bottom)))
                : None)).Strict());

    [Description("Dots per inch across and up")]
    public IO<(double Across, double Up)> Resolution
        => IO.lift(() => {
            (double across, double up) = (HostUtils.GetPrinterDPI(Name, horizontal: true), HostUtils.GetPrinterDPI(Name, horizontal: false));
            return Fault.Unless(across is > 0d and < double.PositiveInfinity && up is > 0d and < double.PositiveInfinity, RhinoReason.Declined, (Name, across, up))
                .Map(_ => (Across: across, Up: up));
        });

    [Description("Page sizes a person can choose for a PDF in Rhino. Hold a longer list to offer more of them for a while")]
    public static Preference<Seq<PrintedPageDefinition>> PdfPages { get; } = Preference.Of(
        IO.lift(static () => toSeq(FilePdf.GetCustomPages()).Strict()).OnMainThread, static pages => IO.lift(() => FilePdf.SetCustomPages([.. pages])).OnMainThread,
        same: Some<Func<Seq<PrintedPageDefinition>, Seq<PrintedPageDefinition>, bool>>(static (left, right) => left.Map(Stated) == right.Map(Stated)));

    private static (string Description, double Width, double Height, UnitSystem Units) Stated(PrintedPageDefinition page)
        => (Conversions.Unset(Optional(page.Description)), page.Width, page.Height, page.Units);

    private static PrintPaper Reached(PrintPaper paper, UnitsNet.Length left, UnitsNet.Length top, UnitsNet.Length right, UnitsNet.Length bottom)
        => paper with { Printable = new SheetBounds(left, bottom, paper.Width - right, paper.Height - top) };

    private static UnitsNet.Length Millimeters(double value) => UnitsNet.Length.FromMillimeters(Quantities.Exact(value));

    // --- [PRINTING]

    [Description("Prints the pages in their order, each on its own paper, and refuses what this machine can't print before the first sheet")]
    public IO<Unit> Print(RhinoDoc doc, params Seq<PageCapture> pages)
        => (from counted in IO.lift(Fault.Unless(Copies > 0, RhinoReason.OutOfRange, Copies))
            from sheets in pages.MapM(page => page.Pages(doc)).Map(static found => found.Flatten().Strict())
            from present in IO.lift(Fault.Unless(!sheets.IsEmpty, RhinoReason.Missing, Name))
            from printed in OperatingSystem.IsMacOS() ? Finished(sheets) : Hosted(sheets)
            select printed).Bracket();

    [SupportedOSPlatform("macos")]
    private IO<Unit> Finished(Seq<PrintedPage> sheets)
        => from ink in use(static () => new MemoryStream())
           from drawn in PrintedPage.Written(sheets, layers: false, ink)
           from printed in AppKitPrinting.Print(ink.ToArray(), Name, Copies)
           select printed;

    [Description("Finds what a printer cannot draw true on each layout, including layouts printed as pictures under marks on Windows")]
    public static IO<Seq<PrintPreflight>> Preflight(RhinoDoc doc, PageCapture capture, Option<UnitsNet.Length> finest = default)
        => capture.Pages(doc).Bind(sheets => sheets.MapM(sheet => sheet.Layout.Traverse(layout =>
            from prepared in sheet.Prepared
            from report in sheet.Print.Preflight(layout, finest)
            select report with { Rasterized = prepared.Rasterized }).As().Bracket())).Map(static reports => reports.Somes().Strict()).Bracket();

    private IO<Unit> Hosted(Seq<PrintedPage> sheets)
        => from ready in sheets.MapM(static sheet => sheet.Prepared)
           from possible in IO.lift(Fault.Unless(OperatingSystem.IsWindows() || ready.ForAll(static sheet => sheet.Page.Settings.IsSome && sheet.Marks.IsEmpty),
               RhinoReason.Unsupported, nameof(PageMark)))
           let runs = toSeq(ready.Segment(static (sheet, before, _) => sheet.Page.Settings.IsNone || before.Page.Settings.IsNone
               || sheet.Rasterized || before.Rasterized || sheet.Page.Print.Paper != before.Page.Print.Paper
               || !sheet.Page.Print.Reduced.IsFull || !before.Page.Print.Reduced.IsFull)).Map(static run => toSeq(run).Strict()).Strict()
           from printed in Collated(runs, Copies, (run, each) => (OperatingSystem.IsWindows() && (run[0].Page.Settings.IsNone || run[0].Rasterized)
               ? GdiPrinting.Print(run[0].Page, run[0].Marks, Name, each) : Sent(run.Map(static row => row.Page), [], each)).Bracket())
           select printed;

    private IO<Unit> Sent(Seq<PrintedPage> sheets, Seq<ViewCaptureSettings> ready, int copies)
        => sheets.Head.Match(
            Some: sheet => IO.lift(sheet.Settings.ToFin(Fault.Of(RhinoReason.Missing, nameof(ViewCaptureSettings))))
                .Bind(stated => sheet.Drawn(stated, settings => Sent(sheets.Tail, ready.Add(settings), copies))),
            None: () => Calls.Accepted(() => ViewCapture.SendToPrinter(Name, [.. ready], copies)).OnMainThread);

    internal static IO<Unit> Collated<T>(Seq<T> runs, int copies, Func<T, int, IO<Unit>> job)
        => runs.Count is 1 ? job(runs[0], copies) : toSeq(Range(0, copies)).IterM(_ => runs.IterM(run => job(run, 1)));
}
