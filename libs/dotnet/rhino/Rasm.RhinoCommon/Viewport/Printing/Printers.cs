using Rasm.Drafting;
using Rasm.RhinoCommon.Document.Units;
using Rhino;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport.Printing;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PrinterMargins(UnitsNet.Length Left, UnitsNet.Length Top, UnitsNet.Length Right, UnitsNet.Length Bottom);

public sealed record PrinterForm(string Name, UnitsNet.Length Width, UnitsNet.Length Height, HashMap<SheetOrientation, PrinterMargins> Margins);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Printers {

    // --- [PRINTERS]

    public static IO<Seq<PrinterForm>> Forms(string printer)
        => IO.lift(() => Conversions.Rows(HostUtils.GetPrinterFormNames(printer)).Choose(form =>
                from size in Conversions.Present(HostUtils.GetPrinterFormSize(printer, form, out double width, out double height), (Width: width, Height: height))
                select new PrinterForm(form, Millimeters(size.Width), Millimeters(size.Height), toHashMap(toSeq(SheetOrientation.Items).Choose(orientation => Conversions.Present(
                    HostUtils.GetPrinterFormMargins(printer, form, orientation.Map(portrait: true, landscape: false), out double left, out double top, out double right, out double bottom),
                    (orientation, new PrinterMargins(Millimeters(left), Millimeters(top), Millimeters(right), Millimeters(bottom))))))))
            .Strict());

    public static IO<(double Horizontal, double Vertical)> Resolution(string printer)
        => Products.Accepted(() => {
            (double Horizontal, double Vertical) dots = (Horizontal: HostUtils.GetPrinterDPI(printer, horizontal: true), Vertical: HostUtils.GetPrinterDPI(printer, horizontal: false));
            return (dots is ( > 0d, > 0d), dots);
        });

    private static UnitsNet.Length Millimeters(double value) => UnitsNet.Length.FromMillimeters(Quantities.Exact(value));

    // --- [CUSTOM_PAGES]

    public static IO<T> WithCustomPages<T>(Seq<PrintedPageDefinition> pages, IO<T> write)
        => Products.Acquired(
            IO.lift(() => FilePdf.SetCustomPages([.. FilePdf.GetCustomPages(), .. pages])).OnUiThread(),
            _ => IO.lift(() => FilePdf.SetCustomPages(FilePdf.GetCustomPages().GroupBy(Stated).SelectMany(held => held.Skip(pages.Filter(page => Stated(page) == held.Key).Count)))).OnUiThread())
            .Bind(_ => write).Bracket();

    private static (string Description, double Width, double Height, UnitSystem Units) Stated(PrintedPageDefinition page) => (Conversions.Unset(Optional(page.Description)), page.Width, page.Height, page.Units);
}
