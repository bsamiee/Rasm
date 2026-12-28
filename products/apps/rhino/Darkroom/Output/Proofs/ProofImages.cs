using System.Drawing;
using System.Globalization;
using System.Numerics;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Pictures;
using Darkroom.Queue;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Metal;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Accessibility;
using Rasm.Skia.AppKit;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Media;
using Rasm.Storage.Files;
using Rhino;
using SkiaSharp;

namespace Darkroom.Output.Proofs;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ProofImages {
    private static readonly DisplayMapping.Coordinates s_coordinates = new(Some((Vector3.Zero, Vector3.One))) { UseAlpha = true };
    private static readonly SKColorSpace s_srgb = SKColorSpace.CreateSrgb();

    internal static ItemPicture.Live Print(RhinoDoc doc, PlannedFile.Print print, EffectChain stack, LayerKey layer,
        Option<DifferenceGain> difference = default, float exposure = 0f, Option<(UnitPoint At, double Scale)> detail = default)
        => new((print.Identity, stack, print.Output, layer, difference, exposure, detail), size => {
            return detail.Match(
                Some: place => KeptFrames.Reading(doc, print.Source, KeptSize.Print, kept =>
                    Shown(kept with { Window = Around(kept.Window.IfNone(new Rectangle(Point.Empty, kept.Camera.Pixels)), place.At, size, place.Scale) })),
                None: () => PictureCache.Of(doc).Kept(doc, print.Source, KeptSize.Picture, frame => IO.lift(frame.Rendered).Bind(Shown)));

            IO<Rasm.Skia.Media.ImageSource> Shown(RenderedView kept)
                => Mapped(print.Output.Proof(kept, stack, print.PaperWidth, layer, difference), size,
                    difference.IsSome ? None : Mapping(print.Output, layer), exposure);
        });

    private static Rectangle Around(Rectangle sheet, UnitPoint at, SKSizeI shown, double scale) {
        (int left, int width) = Part(sheet.Width, at.Vector.X, shown.Width);
        (int top, int height) = Part(sheet.Height, at.Vector.Y, shown.Height);
        return new(sheet.Left + left, sheet.Top + top, width, height);

        (int Start, int Length) Part(int length, float middle, int pixels) {
            int part = int.Clamp(int.CreateSaturating(double.Round(pixels / scale, MidpointRounding.AwayFromZero)), 1, length);
            return (int.Clamp(int.CreateSaturating(double.Round(middle * length - part / 2d, MidpointRounding.AwayFromZero)), 0, length - part), part);
        }
    }

    internal static LivePicture Displayed(ItemPicture.Live picture, string title, Option<DisplayMapping> mapping, bool enlarged = false)
        => new(picture) {
            Rules = new() {
                Fit = ImageFit.Contain,
                Rendering = !enlarged && mapping.ForAll(static display => display is DisplayMapping.Color) ? ImageRendering.Auto : ImageRendering.CrispEdges,
            },
            Accessibility = new() { Role = AccessibilityRole.Image, Label = title },
        };

    internal static LivePicture CoordinatePreview(DeliveryPlan plan, PlannedFile.Auxiliary file)
        => Displayed(new ItemPicture.Live((plan.Key, file), size => Mapped(
            from camera in IO.lift(file.Camera.ToFin(Fault.Of(FinishingReason.Missing, nameof(CameraView))))
            from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
            from grade in IO.lift(plan.Grade(file))
            from pixels in OutputExport.Coordinates(camera, grade, extent, file.Region)
            select pixels, size, s_coordinates)), file.DisplayName, s_coordinates);

    internal static Option<DisplayMapping> Mapping(OutputTarget target, LayerKey key) => key switch {
        LayerKey.InverseDepth => DisplayMapping.For(PlaneRole.InverseDepth),
        LayerKey.Position => Some<DisplayMapping>(new DisplayMapping.Coordinates { UseAlpha = true }),
        LayerKey.Matte => Some<DisplayMapping>(new DisplayMapping.Color(None)),
        LayerKey.Channel { Source: RenderChannel.Standard source } => toSeq(RenderGuide.Items).Find(guide => guide.Channel == source).Bind(static guide => DisplayMapping.For(guide.Plane))
            || Some<DisplayMapping>(new DisplayMapping.Color(None)),
        LayerKey.Beauty or LayerKey.Raw or LayerKey.Effect or LayerKey.Stage when target.BitDepth.Levels.IsNone || target.HighRange
            => Some<DisplayMapping>(new DisplayMapping.Color(Some(ViewTransform.PbrNeutral)) { Unstated = Some(ColorEncoding.LinearSrgb) }),
        LayerKey.Beauty or LayerKey.Raw or LayerKey.Effect or LayerKey.Stage or LayerKey.Channel => None,
    };

    internal static Option<DisplayMapping> Mapping(Option<DisplayMapping> whole, Option<string> channel)
        => channel.Map<DisplayMapping>(name => DisplayMapping.ForChannel(name, whole)) || whole;

    // --- [SHEETS]

    internal static IO<Seq<OutputProof.Sheet>> Read(OutputProof.Reading file, FileStamp stamp, bool coordinates, CultureInfo culture) {
        string path = file.Path.To();
        return ImageFormat.Of(path) == Some(ImageFormat.Exr)
            ? PictureFile.Exr.Open(path, static source => IO.pure(source.Planes.Strict())).Bind(planes =>
                IO.lift(Fault.Unless(!planes.IsEmpty, ImagingReason.NoSamples, file.Path)).Map(_ => planes.Map(plane => Channels(plane, planes.Exists(other => other.Part != plane.Part))).Strict()))
            : PictureFile.Open(path, static image => image.Document).Map(static found => found.ToSeq().Bind(static document => document.Layers).Bind(static layer => layer.Rasters()).Strict()).Map(layers => Sheet(new Key.Named(nameof(Picture)),
                    Word(layers.IsEmpty ? "Files.Layer.AllInFile" : "Files.Layer.Composite"), _ => PictureFile.Read(path))
                .Cons(layers.Map((layer, index) => Layer(layer, new Key.Ordinal((uint)index))).Flatten()).Strict());

        string Word(string key) => Wording.Write(culture, key);

        Seq<OutputProof.Sheet> Layer((Seq<string> Path, DocumentLayer.Raster Layer) row, Key key) {
            (string label, DocumentLayer.Raster layer) = (string.Join(" / ", row.Path), row.Layer);
            return Seq(Sheet(key, label, _ => layer.Pixels.Cut())) + layer.Mask.Map(mask => Sheet(new Key.Named(nameof(layer.Mask)).Under(key),
                Wording.Write(culture, "Files.Layer.Mask", ("layer", label)), _ => mask.Cut(), new DisplayMapping.Scalar(ChannelSource.InputAlpha, Some(new LevelRange(0f, 1f))))).ToSeq();
        }

        OutputProof.Sheet Channels(ExrPlane plane, bool multipart) {
            string label = string.Join(" / ", (Conversions.Present(multipart, Wording.Write(culture, "Files.Proof.Part", ("part", plane.Part + 1))).ToSeq()
                + plane.PartName.Filter(part => plane.Layer.Exists(layer => !string.Equals(part, layer, StringComparison.Ordinal))).ToSeq())
                .Add(plane.Name.IfNone(() => plane.Channels is [var only] ? only : Word("Files.Layer.Picture"))));
            bool mapped = coordinates && plane.Components is { Count: 4 } components && components.ToHashSet(StringComparer.Ordinal).SetEquals(["R", "G", "B", "A"]);
            return Sheet(new Key.Path([new Key.Ordinal((uint)plane.Part), .. plane.Channels.Map<Key>(static channel => new Key.Named(channel))]), label,
                channel => PictureFile.Exr.Open(path, source => source.Read(plane, channel || plane.DefaultSample)), mapped ? s_coordinates : DisplayMapping.For(plane), plane);
        }

        OutputProof.Sheet Sheet(Key key, string label, Func<Option<string>, IO<PixelFrame>> read, Option<DisplayMapping> mapping = default, Option<ExrPlane> plane = default) {
            Option<PixelExtent> extent = plane.Bind(static held => held.DisplayExtent);
            Option<string> lead = extent.Map(size => Wording.Write(culture, "Frame.Pixels", ("w", size.Width), ("h", size.Height)));
            bool deep = plane.Exists(static held => held.Deep);
            return new(key, label, detail => {
                Option<string> channel = detail.Bind(static held => held.Channel);
                return new ItemPicture.Live((file.Request, key, detail), size => Mapped(stamp.Held(file.Path, read(channel)), size,
                    Mapping(mapping, channel), detail.Map(static held => held.Exposure).IfNone(0f)));
            }) {
                Mapping = mapping, Extent = extent, Deep = deep, Lead = lead,
                Channels = plane.Map(static held => held.Channels).Filter(static channels => channels.Count > 1).IfNone([]),
                Note = Some(string.Join(" · ", lead.ToSeq().Add(deep ? Word("Files.Proof.Deep") : MappingNote(mapping, culture)))),
            };
        }
    }

    internal static string MappingNote(Option<DisplayMapping> mapping, CultureInfo culture)
        => Wording.Write(culture, mapping.Map(static display => display switch {
            DisplayMapping.Distance { Reciprocal: true } => "Files.Proof.InverseDistance",
            DisplayMapping.Distance => "Files.Proof.Distance",
            DisplayMapping.Normal => "Files.Proof.Normal",
            DisplayMapping.Coordinates { Interval.IsSome: true } => "Files.Proof.Coordinates",
            DisplayMapping.Coordinates => "Files.Proof.Position",
            DisplayMapping.Identifiers => "Files.Proof.Identifiers",
            DisplayMapping.Scalar { Interval.IsSome: true } => "Files.Proof.Mask",
            DisplayMapping.Scalar => "Files.Proof.Scalar",
            DisplayMapping.Color { Formation.IsSome: true } => "Files.Proof.ToneMapped",
            DisplayMapping.Color => "Files.Proof.Display",
        }).IfNone("Files.Proof.Display"));

    private static IO<Rasm.Skia.Media.ImageSource> Mapped(IO<PixelFrame> frame, SKSizeI size, Option<DisplayMapping> mapping = default, float exposure = 0f)
        => (from opened in frame
            from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
            let display = mapping.IfNone(() => DisplayMapping.For(opened))
            let mode = display is DisplayMapping.Color color ? color with { Exposure = exposure } : display
            from pass in mode.Preview(opened, extent)
            from renderer in MetalRenderer.Default
            from pixels in pass is Picture.Image { Source: Rasm.Imaging.Pixels.ImageSource.Frame direct } ? IO.pure(direct.Data) : renderer.Rendered(pass)
            from lease in IO.lift(renderer.Textures.Leased(pixels))
            from source in IO.lift(MetalImages.Backed(lease.Texture, lease, s_srgb))
            select source).Bracket();
}
