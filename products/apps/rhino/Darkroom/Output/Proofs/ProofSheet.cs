using System.ComponentModel;
using System.Drawing;
using System.Globalization;
using Darkroom.Output.Formats;
using Darkroom.Pictures;
using Rasm.Drafting;
using Rasm.Drafting.Sheets;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino.DocObjects;

namespace Darkroom.Output.Proofs;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("The paper of a proof. Without a size it is the smallest of the region that shows the print at its full size")]
internal sealed record ProofPaper(Option<SheetSize> Size = default) : INamedValues<ProofPaper> {
    public static Seq<(string Name, ProofPaper Value)> NamedValues { get; }
        = [("Fitted", new ProofPaper()), .. SheetSize.Published.Map(static size => (size.Name, new ProofPaper(Some(size))))];

    [Description("The sheet for a print of these sides and the scale it is printed at, which is below one where no sheet is large enough")]
    internal Fin<(Sheet Sheet, DrawingScale Scale)> Holding((UnitsNet.Length Width, UnitsNet.Length Height) print, UnitsNet.Length margin) {
        DraftingConvention practice = Size.Map(static size => DraftingConvention.Of(size) with { Sizes = [size] })
            .IfNone(static () => FrameRatio.Metric(LocalText.Culture) ? DraftingConvention.Iso : DraftingConvention.Ncs);
        return from scales in ScaleSeries.Validated(practice.Scales.Members.Filter(static scale => scale <= DrawingScale.Full).Strict(), practice.Scales.Notation)
               from sheet in (practice with { Scales = scales }).Fit(print.Width, print.Height, Some(margin)).ToFin(Fault.Of(RhinoReason.OutOfRange, print))
               select sheet;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ProofSheet {
    private const double Density = 300d;

    private static readonly UnitsNet.Length s_title = UnitsNet.Length.FromMillimeters(3.5m);
    private static readonly UnitsNet.Length s_text = UnitsNet.Length.FromMillimeters(2.5m);
    private static readonly UnitsNet.Length s_foot = UnitsNet.Length.FromMillimeters(12);

    [Description("A PDF page with the print at the size it is made for, over its name and how it was made. It is printed at actual size")]
    internal static IO<Unit> Written(RenderedView print, EffectChain stack, Stream stream, Option<PrintResolution> stated, Seq<string> caption, ProofPaper paper) {
        Size pixels = print.Window.Map(static window => window.Size).IfNone(print.Camera.Pixels);
        return (from resolution in stated.Match(Some: IO.pure, None: () => OutputTarget.Resolution(print.Document))
                let printed = Printed(resolution, pixels)
                from held in IO.lift(() => paper.Holding(printed, s_foot))
                let space = held.Sheet.DrawingSpace
                let size = (Width: held.Scale.ToPaper(printed.Width), Height: held.Scale.ToPaper(printed.Height))
                from page in IO.lift(PagePrint.Validated(held.Sheet.Extent, PrintPaper.Of(held.Sheet), DrawingScale.Full, double.Max(Density, pixels.Width / size.Width.Inches.ToDouble())))
                from encoded in use(static () => new MemoryStream())
                from rendered in new OutputTarget.Flat(ImageFormat.Png).Encoded(print, stack, encoded, Some(resolution))
                from picture in use(() => new Bitmap(new MemoryStream(encoded.ToArray())))
                from font in IO.lift(() => print.Document.DimStyles.Current.Font).OnMainThread
                from lines in IO.lift(() => Seq(
                        Line(font, caption, s_title, (space.Left, space.Bottom + s_foot - s_text)),
                        Line(font, Described(print.Camera, resolution, held.Sheet, held.Scale, pixels), s_text, (space.Left, space.Bottom + s_text * 1.8m)))
                    .Traverse(identity).As())
                let shown = (PageMark)new PageMark.Image(picture, (space.Center.X - size.Width / 2, space.Center.Y + (s_foot - size.Height) / 2), size)
                from file in use(static () => new MemoryStream())
                from drawn in Captures.Save(print.Document, new CaptureOutput.Pdf(IterableNE.singleton<PdfSource>(new PdfSource.Blank(page, shown.Cons(lines))), new PageText()),
                    new Func<int, IO<Stream>>(_ => IO.pure<Stream>(file)))
                from written in IO.liftVAsync(env => stream.WriteAsync(file.ToArray(), env.Token).ToUnit())
                select written).Bracket();
    }

    [Description("The sides a picture prints at. One that states no density prints at that of a proof")]
    private static (UnitsNet.Length Width, UnitsNet.Length Height) Printed(PrintResolution resolution, Size pixels)
        => resolution.Paper(pixels).IfNone(() => (UnitsNet.Length.FromInches(pixels.Width / Density), UnitsNet.Length.FromInches(pixels.Height / Density)));

    private static Seq<string> Described(CameraView camera, PrintResolution resolution, Sheet sheet, DrawingScale scale, Size pixels) {
        CultureInfo culture = LocalText.Culture;
        ScaleSeries scales = sheet.Convention.Scales;
        Option<string> drawn = from across in Conversions.Present(camera.Lens is CameraLens.Parallel, new CameraMeasure.Extent(CameraMeasureAxis.Horizontal, camera.Unit)).Bind(measure => measure.Of(camera))
                               from stated in DrawingScale.Between(scale.ToPaper(Printed(resolution, camera.Pixels).Width), Quantities.From(across, camera.Unit)).ToOption()
                               select scales.Nearest(stated, 0.001m).Bind(scales.Notation).IfNone(() => string.Create(culture, $"1:{stated.ModelPerPaper:0.##}"));
        return [
            scale.IsFull ? Wording.Write(culture, "ProofSheet.Full", ("sheet", sheet.Size.Name))
                : Wording.Write(culture, "ProofSheet.Reduced", ("sheet", sheet.Size.Name), ("share", scale.PaperPerModel.ToString("P0", culture))),
            .. drawn.Map(value => Wording.Write(culture, "ProofSheet.Scale", ("scale", value))).ToSeq(),
            Wording.Write(culture, "Frame.Pixels", ("w", pixels.Width), ("h", pixels.Height)),
            DarkroomPlugIn.Today.ToString("D", culture),
        ];
    }

    private static Fin<PageMark> Line(Rhino.DocObjects.Font font, Seq<string> said, UnitsNet.Length height, (UnitsNet.Length X, UnitsNet.Length Y) at) {
        string words = string.Join(" · ", said);
        return FieldText.Of(() => $"{words}").Map<PageMark>(text =>
            new PageMark.Text(text, at, height, font, Color.Black, TextHorizontalAlignment.Left, TextVerticalAlignment.Top));
    }
}
