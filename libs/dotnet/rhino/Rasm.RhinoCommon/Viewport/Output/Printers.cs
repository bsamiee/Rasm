using System.Drawing;
using Rasm.Drafting;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.Display;
using Rhino.FileIO;
using Rhino.Runtime;
using SuperLinq;

namespace Rasm.RhinoCommon.Viewport.Output;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PrinterMargins(UnitsNet.Length Left, UnitsNet.Length Top, UnitsNet.Length Right, UnitsNet.Length Bottom);

public sealed record PrinterForm(string Name, UnitsNet.Length Width, UnitsNet.Length Height, HashMap<SheetOrientation, PrinterMargins> Margins);

public sealed record PageTile(ViewCaptureSettings Page, Rectangle Area) {
    public Option<Guid> Mode { get; init; }

    public unsafe IO<T> Read<T>(Func<PixelView, T> read)
        => IO.lift(() =>
            from valid in Fault.Unless(Viewports.ContainsPixels(Area), RhinoReason.OutOfRange, Area)
            from tiles in Native.Sent(Mode, mode => Native.Rows<rhino_pixels, Fin<T>>(this, pixels => PixelView.Read(pixels, read),
                rows => HostNative.rhino_print_tile_draw((void*)Interop.NativeNonConstPointer(Page), mode, Area, *rows), this))
            from tile in tiles.Head.ToFin(Fault.Of(RhinoReason.Missing, this))
            from value in tile
            select value).OnMainThread;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Printers {

    // --- [PRINTERS]

    public static IO<Seq<string>> Names => IO.lift(static () => Conversions.Rows(HostUtils.GetPrinterNames()));

    public static IO<Seq<PrinterForm>> Forms(string printer)
        => IO.lift(() => Conversions.Rows(HostUtils.GetPrinterFormNames(printer)).Choose(form =>
                from size in Conversions.Present(HostUtils.GetPrinterFormSize(printer, form, out double width, out double height), (Width: width, Height: height))
                select new PrinterForm(form, Millimeters(size.Width), Millimeters(size.Height), toHashMap(toSeq(SheetOrientation.Items).Choose(orientation => Conversions.Present(
                    HostUtils.GetPrinterFormMargins(printer, form, orientation.Map(portrait: true, landscape: false), out double left, out double top, out double right, out double bottom),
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

    // --- [CUSTOM_PAGES]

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
