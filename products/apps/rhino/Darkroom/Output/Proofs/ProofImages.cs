using System.Drawing;
using System.Globalization;
using System.Numerics;
using Darkroom.Output.Delivery;
using Darkroom.Output.Formats;
using Darkroom.Pictures;
using Darkroom.Queue.Frames;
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
using Rhino.Render;
using SkiaSharp;

namespace Darkroom.Output.Proofs;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ProofImages {
    private static readonly ColorEncoding s_linear = ColorEncoding.Srgb with { Transfer = new Transfer.Linear() };
    private static readonly DisplayMapping.Coordinates s_coordinates = new(Some((Vector3.Zero, Vector3.One))) { UseAlpha = true };
    private static readonly LevelRange s_unit = new(0f, 1f);
    private static readonly SKColorSpace s_srgb = SKColorSpace.CreateSrgb();
    private static readonly FileExtension s_tif = FileExtension.Create(".tif");
    private static readonly FileExtension s_tiff = FileExtension.Create(".tiff");

    internal static ItemPicture.Live Print(RhinoDoc doc, PlannedFile.Print print, EffectChain stack, LayerKey layer,
        Option<DifferenceGain> difference = default, float exposure = 0f, Option<(UnitPoint At, double Scale)> detail = default)
        => new((print.Identity, print.LegacyTime, stack, print.Output, layer, difference, exposure, detail), size => {
            return detail.Match(
                Some: place => KeptFrames.Reading(doc, print.Source, KeptSize.Print, kept =>
                    Shown(kept with { Window = Around(kept.Window.IfNone(new Rectangle(Point.Empty, kept.Camera.Pixels)), place.At, size, place.Scale) })),
                None: () => PictureCache.Of(doc).Kept(doc, print.Source, KeptSize.Picture, frame => IO.lift(frame.Rendered).Bind(Shown)));

            IO<Rasm.Skia.Media.ImageSource> Shown(RenderedView kept)
                => Mapped(print.Output.Proof(kept with { Time = kept.Time || print.LegacyTime }, stack, print.PaperWidth, layer, difference), size,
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
            Spoken = Accessible.Derived with { Role = AccessRole.Image, Label = title },
        };

    internal static LivePicture CoordinatePreview(DeliveryPlan plan, PlannedFile.Auxiliary file)
        => Displayed(new ItemPicture.Live((plan.Key, file), size => Mapped(
            from camera in IO.lift(file.Camera.ToFin(Fault.Of(FinishingReason.Missing, nameof(CameraView))))
            from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
            from grade in IO.lift(file.LensFrame.Map(frame => plan.Grade(frame.Entry)).IfNone(() => plan.Stack))
            from pixels in OutputExport.Coordinates(camera, grade, extent, file.Region)
            select pixels, size, s_coordinates)), file.DisplayName, s_coordinates);

    internal static Option<DisplayMapping> Mapping(OutputTarget target, LayerKey key) => key switch {
        LayerKey.InverseDepth => Some<DisplayMapping>(new DisplayMapping.Distance(Reciprocal: true)),
        LayerKey.Position => Some<DisplayMapping>(new DisplayMapping.Coordinates { UseAlpha = true }),
        LayerKey.Channel { Source: RenderChannel.Standard { Channel: var channel } } => channel switch {
            RenderWindow.StandardChannels.DistanceFromCamera => Some<DisplayMapping>(new DisplayMapping.Distance()),
            RenderWindow.StandardChannels.NormalXYZ => Some<DisplayMapping>(new DisplayMapping.Normal()),
            RenderWindow.StandardChannels.ObjectIds or RenderWindow.StandardChannels.MaterialIds => Some<DisplayMapping>(new DisplayMapping.Identifiers()),
            _ => Some<DisplayMapping>(new DisplayMapping.Color(None)),
        },
        LayerKey.Matte => Some<DisplayMapping>(new DisplayMapping.Color(None)),
        LayerKey.Beauty or LayerKey.Raw or LayerKey.Effect or LayerKey.Stage when target.BitDepth.Levels.IsNone
            || (target is OutputTarget.Heic { Depth: var depth } && depth == OutputDepth.UInt10) || target is OutputTarget.GainMap
            => Some<DisplayMapping>(new DisplayMapping.Color(Some(ViewTransform.PbrNeutral)) { Unstated = Some(s_linear) }),
        LayerKey.Beauty or LayerKey.Raw or LayerKey.Effect or LayerKey.Stage or LayerKey.Channel => None,
    };

    internal static IO<Seq<OutputProof.Sheet>> Read(FilePath path, bool coordinates, CultureInfo culture)
        => path.Extension switch {
            var format when format == Some(OutputTarget.Exr.Suffix) => Rasm.Imaging.Files.ImageFile.Exr.Open(path.To(), static file => IO.pure(file.Planes.Strict())).Bind(planes => {
                bool multipart = planes.Head.Exists(first => planes.Exists(other => first.Part != other.Part));
                return IO.lift(Fault.Unless(!planes.IsEmpty, ImagingReason.NoSamples, path))
                    .Map(_ => planes.Map(plane => ExrSheet(path, plane, multipart, coordinates, culture)).Strict());
            }),
            var format when format == Some(s_tif) || format == Some(s_tiff) => Rasm.Imaging.Files.ImageFile.Document.Sources(path.To()).Map(layers => layers.IsEmpty
                ? Flat(path, culture)
                : new OutputProof.Sheet(new OutputProof.SheetSource.Picture(), Wording.Write(culture, "Files.Layer.Composite"),
                    Rasm.Imaging.Files.ImageFile.Read(path.To())).Cons(layers.Map((source, index) => {
                        string label = string.Join(" / ", source.Path);
                        return Seq(new OutputProof.Sheet(new OutputProof.SheetSource.Document(index, source.Path), label, source.Pixels)) + source.Mask.Map(mask =>
                            new OutputProof.Sheet(new OutputProof.SheetSource.Document(index, source.Path, Mask: true),
                                Wording.Write(culture, "Files.Layer.Mask", ("layer", label)), mask,
                                Some<DisplayMapping>(new DisplayMapping.Scalar(ChannelSource.InputAlpha, Some(s_unit))))).ToSeq();
                    }).Flatten()).Strict()),
            _ => IO.pure(Flat(path, culture)),
        };

    private static OutputProof.Sheet ExrSheet(FilePath path, ExrPlane plane, bool multipart, bool coordinates, CultureInfo culture) {
        Option<string> name = plane.Name;
        string label = string.Join(" / ", (Conversions.Present(multipart,
            Wording.Write(culture, "Files.Proof.Part", ("part", plane.Part + 1))).ToSeq()
            + plane.PartName.Filter(part => plane.Layer.Exists(layer => !string.Equals(part, layer, StringComparison.Ordinal))).ToSeq())
            .Add(name.IfNone(() => plane.Channels is [var only] ? only : Wording.Write(culture, "Files.Layer.Picture"))));
        DisplayMapping mapping = coordinates && plane.Components is { Count: 4 } components
            && components.ToHashSet(StringComparer.Ordinal).SetEquals(["R", "G", "B", "A"]) ? s_coordinates : DisplayMapping.For(plane);
        IO<PixelFrame> ReadChannel(Option<string> channel) => Rasm.Imaging.Files.ImageFile.Exr.Open(path.To(), file => file.Read(plane, channel));
        return new OutputProof.Sheet(new OutputProof.SheetSource.Exr(plane.Part, plane.Layer, plane.Channels), label,
            ReadChannel(plane.DefaultSample), mapping) {
            Plane = Some(plane),
            Components = (plane.Channels.Count < 2 ? Seq<string>() : plane.Channels)
                .Map(channel => (channel, ReadChannel(Some(channel)))).Strict(),
        };
    }

    internal static string SheetNote(OutputProof.Sheet sheet, CultureInfo culture, Option<DisplayMapping> mapping = default)
        => string.Join(" · ", sheet.Extent.Map(size => Wording.Write(culture, "Frame.Pixels", ("w", size.Width), ("h", size.Height))).ToSeq()
            .Add(sheet.Deep ? Wording.Write(culture, "Files.Proof.Deep") : MappingNote(mapping || sheet.Mapping, culture)));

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

    private static Seq<OutputProof.Sheet> Flat(FilePath path, CultureInfo culture) => Seq(new OutputProof.Sheet(new OutputProof.SheetSource.Picture(),
        Wording.Write(culture, "Files.Layer.AllInFile"), Rasm.Imaging.Files.ImageFile.Read(path.To())));

    internal static IO<Rasm.Skia.Media.ImageSource> Mapped(IO<PixelFrame> frame, SKSizeI size, Option<DisplayMapping> mapping = default, float exposure = 0f)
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
