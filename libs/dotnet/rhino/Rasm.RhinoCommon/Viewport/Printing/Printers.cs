using System.Collections.Generic;
using Rasm.Drafting;
using Rasm.RhinoCommon.Document.Units;
using Rhino;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport.Printing;

using UnitsNet;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PrinterMargins(Length Left, Length Top, Length Right, Length Bottom);

public sealed record PrinterForm(string Name, Length Width, Length Height, HashMap<SheetOrientation, PrinterMargins> Margins);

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
        => Products.Accepted(() => (Horizontal: HostUtils.GetPrinterDPI(printer, horizontal: true), Vertical: HostUtils.GetPrinterDPI(printer, horizontal: false)) switch {
            var dots => (dots is ( > 0d, > 0d), dots),
        });

    private static Length Millimeters(double value) => Length.FromMillimeters(Quantities.Exact(value));

    // --- [CUSTOM_PAGES]

    public static IO<T> WithCustomPages<T>(Seq<PrintedPageDefinition> pages, IO<T> write)
        => (from prior in IO.lift(FilePdf.GetCustomPages)
            from added in Products.Changed<IEnumerable<PrintedPageDefinition>>(FilePdf.GetCustomPages, FilePdf.SetCustomPages, [.. prior, .. pages])
            from written in write
            select written).Bracket();
}
