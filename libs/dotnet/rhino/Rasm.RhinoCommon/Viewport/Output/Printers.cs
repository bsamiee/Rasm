using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.Drafting;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.Display;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport.Output;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PrinterMargins(UnitsNet.Length Left, UnitsNet.Length Top, UnitsNet.Length Right, UnitsNet.Length Bottom);

public sealed record PrinterForm(string Name, UnitsNet.Length Width, UnitsNet.Length Height, HashMap<SheetOrientation, PrinterMargins> Margins);

public sealed record PageTile(ViewCaptureSettings Page, Rectangle Area) {
    public Option<DisplayPipelineAttributes> Attributes { get; init; }

    public IO<T> Read<T>(Func<PixelView, T> read) => IO.lift(() => Native.Available ? Drawn(read) : Fin.Fail<T>(Fault.Of(RhinoReason.Unavailable, nameof(PageTile)))).OnMainThread;

    private unsafe Fin<T> Drawn<T>(Func<PixelView, T> read)
        => Native.Rows<rasm_rhino_pixels, Fin<T>>(this, pixels => Viewed(pixels, read), rows => HostNative.rasm_rhino_print_tile_draw(
                (void*)Interop.NativeNonConstPointer(Page), (void*)Attributes.Map(ConstPointer).IfNone(0), Area, *rows), this)
            .Bind(static rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, nameof(PageTile))).Bind(static only => only));

    private static unsafe Fin<T> Viewed<T>(rasm_rhino_pixels pixels, Func<PixelView, T> read)
        => DisplayPixelFormat.TryGet(pixels.format, out DisplayPixelFormat? format)
            ? read(new PixelView(pixels.region.Size, checked((int)pixels.stride), format, new ReadOnlySpan<byte>(pixels.data, checked((int)pixels.length)), pixels.bottom_up))
            : Fin.Fail<T>(Fault.Of(RhinoReason.Mismatched, pixels.format));

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ConstPointer")]
    private static extern nint ConstPointer(DisplayPipelineAttributes attributes);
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
        => Products.Accepted(() => (HostUtils.GetPrinterDPI(printer, horizontal: true), HostUtils.GetPrinterDPI(printer, horizontal: false)) switch {
            ( > 0d and var horizontal, > 0d and var vertical) => (Accepted: true, Out: (Horizontal: horizontal, Vertical: vertical)),
            var refused => (Accepted: false, Out: refused),
        });

    private static UnitsNet.Length Millimeters(double value) => UnitsNet.Length.FromMillimeters(Quantities.Exact(value));

    // --- [CUSTOM_PAGES]

    public static IO<T> WithCustomPages<T>(Seq<PrintedPageDefinition> pages, IO<T> write)
        => Products.Acquired(
                IO.lift(() => FilePdf.SetCustomPages([.. FilePdf.GetCustomPages(), .. pages])).OnMainThread,
                _ => IO.lift(() => FilePdf.SetCustomPages(FilePdf.GetCustomPages().GroupBy(Stated).SelectMany(held => held.Skip(pages.Filter(page => Stated(page) == held.Key).Count)))).OnMainThread)
            .Bind(_ => write)
            .Bracket();

    private static (string Description, double Width, double Height, UnitSystem Units) Stated(PrintedPageDefinition page)
        => (Conversions.Unset(Optional(page.Description)), page.Width, page.Height, page.Units);
}
