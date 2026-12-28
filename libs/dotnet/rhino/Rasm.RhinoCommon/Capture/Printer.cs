using System.ComponentModel;
using System.Runtime.Versioning;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.FileIO;
using Rhino.Runtime;
using SuperLinq;

namespace Rasm.RhinoCommon.Capture;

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

    private IO<Unit> Hosted(Seq<PrintedPage> sheets)
        => from possible in IO.lift(Fault.Unless(OperatingSystem.IsWindows() || sheets.ForAll(static sheet => sheet.Settings.IsSome), RhinoReason.Unsupported, nameof(PageMark)))
           from unmarked in sheets.Filter(static sheet => sheet.Settings.IsSome).IterM(static sheet => sheet.Unmarked)
           let runs = toSeq(sheets.Segment(static (sheet, before, _) => sheet.Settings.IsSome != before.Settings.IsSome || sheet.Print.Paper != before.Print.Paper
               || Seq(sheet, before).Exists(static either => !either.Print.Reduced.IsFull))).Map(static run => toSeq(run).Strict()).Strict()
           from printed in Collated(runs, Copies, (run, each) => (OperatingSystem.IsWindows() && run.ForAll(static sheet => sheet.Settings.IsNone)
               ? GdiPrinting.Print(run, Name, each) : Sent(run, [], each)).Bracket())
           select printed;

    private IO<Unit> Sent(Seq<PrintedPage> sheets, Seq<ViewCaptureSettings> ready, int copies)
        => sheets.Head.Match(
            Some: sheet => sheet.Plain(settings => Sent(sheets.Tail, ready.Add(settings), copies)),
            None: () => Calls.Accepted(() => ViewCapture.SendToPrinter(Name, [.. ready], copies)).OnMainThread);

    internal static IO<Unit> Collated<T>(Seq<T> runs, int copies, Func<T, int, IO<Unit>> job)
        => runs.Count is 1 ? job(runs[0], copies) : toSeq(Range(0, copies)).IterM(_ => runs.IterM(run => job(run, 1)));
}
