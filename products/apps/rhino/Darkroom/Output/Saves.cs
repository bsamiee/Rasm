using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Darkroom.Catalog;
using Darkroom.Chain;
using Darkroom.Queue;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Metal;
using Rasm.Rhino;
using Rasm.Rhino.Document.Files;
using Rasm.Rhino.Render.Sessions;
using Rasm.Rhino.Render.Settings;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Wacton.Unicolour;

namespace Darkroom.Output;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record IdentitySource(ushort Id, Option<string> Name, Vector3 Color);

[SmartEnum<RenderWindow.StandardChannels>(SkipIComparable = true, SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
internal sealed partial class SavedChannel {

    // --- [ITEMS]

    private const ushort IdMask = 0x7FFF;

    public static readonly SavedChannel Distance = new(RenderWindow.StandardChannels.DistanceFromCamera, "Depth", None, associated: false,
        static (_, plane, reader, _) => Seq(
            reader.Naming.Depth(plane), new ExrLayer<PixelPass>("InverseDepth", new PixelPass.Positional(plane, new PositionalOperation.Reciprocal()), ExrChannels.Z)));
    public static readonly SavedChannel Normals = new(RenderWindow.StandardChannels.NormalXYZ, "Normal", None, associated: false,
        static (name, plane, reader, camera) => Seq(reader.Naming.Normals(name, plane, camera.Filter(_ => reader.View))));
    public static readonly SavedChannel Albedo = new(RenderWindow.StandardChannels.AlbedoRGB, "DiffCol", None, associated: false,
        static (name, plane, _, _) => Seq(new ExrLayer<PixelPass>(name, plane, ExrChannels.Rgb)));
    public static readonly SavedChannel MaterialIds = new(RenderWindow.StandardChannels.MaterialIds, "IndexMA",
        Some<Func<RhinoDoc, Seq<IdentitySource>>>(static document => toSeq(document.RenderMaterials).Map(static material => {
            using Material simulated = material.ToMaterial(RenderTexture.TextureGeneration.Skip);
            return new IdentitySource((ushort)(material.RenderHash & IdMask), Conversions.Present(material.Name), Light(simulated.DiffuseColor));
        }).Strict()),
        associated: false,
        static (name, plane, _, _) => Seq(new ExrLayer<PixelPass>(name, plane, ExrChannels.V)));
    public static readonly SavedChannel ObjectIds = new(RenderWindow.StandardChannels.ObjectIds, "IndexOB",
        Some<Func<RhinoDoc, Seq<IdentitySource>>>(static document => toSeq(document.Objects.GetObjectList(ObjectType.AnyObject)).Map(found =>
            new IdentitySource((ushort)(RhinoMath.CRC32(0u, found.Id.ToByteArray()) & IdMask), Conversions.Present(found.Attributes.Name), Light(found.Attributes.DrawColor(document)))).Strict()),
        associated: false,
        static (name, plane, _, _) => Seq(new ExrLayer<PixelPass>(name, plane, ExrChannels.V)));
    public static readonly SavedChannel WireframePoints = Wireframe(RenderWindow.StandardChannels.WireframePointsRGBA);
    public static readonly SavedChannel WireframeIsocurves = Wireframe(RenderWindow.StandardChannels.WireframeIsocurvesRGBA);
    public static readonly SavedChannel WireframeCurves = Wireframe(RenderWindow.StandardChannels.WireframeCurvesRGBA);
    public static readonly SavedChannel WireframeAnnotations = Wireframe(RenderWindow.StandardChannels.WireframeAnnotationsRGBA);

    public string PartName { get; }

    public Option<Func<RhinoDoc, Seq<IdentitySource>>> Sources { get; }

    private readonly bool _associated;

    [UseDelegateFromConstructor]
    public partial Seq<ExrLayer<PixelPass>> Layers(string name, PixelPass plane, LayerReader reader, Option<Camera> camera);

    private static SavedChannel Wireframe(RenderWindow.StandardChannels channel)
        => new(channel, channel.ToString(), None, associated: true, static (name, plane, _, _) => Seq(new ExrLayer<PixelPass>(name, plane, ExrChannels.Rgba)));

    private static Vector3 Light(Color color) => RampTables.Lights([new Unicolour(ColourSpace.Rgb255, color.R, color.G, color.B)], ChainScene.Working.Gamut)[0].AsVector3();

    // --- [PLANES]

    public PixelPass Plane(PixelFrame frame)
        => new PixelPass.Data(new ImageSource.Frame(frame)) switch {
            var read when _associated => new PixelPass.Positional(read, new PositionalOperation.Unpremultiply()),
            var read => toSeq(GuideRole.Items).Find(role => role.Channel == Key).Map(role => role.Measured(read, frame.Size, None)).IfNone(read),
        };

    // --- [IDENTITIES]

    public Fin<Seq<IdentitySource>> Identified(RhinoDoc doc, SaveSource source, PixelFrame ids)
        => Sources.Traverse(sources => source.Cropped(ids).Map(crop => Present(crop.Pixels.Span) switch {
            var present => toSeq(sources(doc).Filter(owner => present[owner.Id]).Fold(Map<ushort, IdentitySource>(), static (held, owner) =>
                held.AddOrUpdate(owner.Id, same => same with { Name = Conversions.Present(string.Join(", ", same.Name.ToSeq() + owner.Name.ToSeq())) }, owner)).Values).Strict(),
        })).As().Map(static found => found.IfNone([]));

    private static bool[] Present(ReadOnlySpan2D<Vector4> ids) {
        bool[] present = new bool[ushort.MaxValue + 1];
        foreach (ref readonly Vector4 pixel in ids)
            present[(ushort)pixel.X] = true;
        return present;
    }
}

internal sealed record SaveSource(RenderWindow Rendering, ChainScene Scene, OverscanFrame Frame, Option<RenderRegion> Region) {

    // --- [FRAMES]

    public IO<PixelFrame> Linear
        => Read(RenderWindow.StandardChannels.RGBA).Bind(read => Rendered(new PixelPass.Positional(new PixelPass.Data(new ImageSource.Frame(read)), new PositionalOperation.Unpremultiply())));

    public IO<(PixelFrame Frame, Option<ColorEncoding> Encoding)> Formed(OutputDepth depth)
        => depth.Levels.IsSome
            ? (from bitmap in use(Products.Of(Rendering.GetBitmap))
               from padded in IO.lift(Padded(bitmap.Width, bitmap.Height))
               let window = Window
               from extent in IO.lift(PixelExtent.Validated(window.Width, window.Height))
               from read in IO.lift(() => {
                   using Bitmap pixels = bitmap.Clone(new Rectangle(window.X + Frame.Pad.Width, window.Y + Frame.Pad.Height, window.Width, window.Height), PixelFormat.Format32bppArgb);
                   BitmapData data = pixels.LockBits(new(0, 0, pixels.Width, pixels.Height), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
                   try {
                       return PixelFrame.From(data.Scan0, data.Stride, window.Location, extent, Frame.Frame, PixelLayout.Bgra32);
                   } finally {
                       pixels.UnlockBits(data);
                   }
               })
               select (read, Option<ColorEncoding>.None)).Bracket()
            : Linear.Map(static frame => (frame, Some(ChainScene.Working)));

    public IO<Seq<(SavedChannel Channel, PixelFrame Frame)>> Channels(bool position)
        => from state in RenderWindowScope.Borrow(Rendering).ChannelState()
        let requested = toHashSet(state.Requested)
        from frames in toSeq(SavedChannel.Items)
            .Filter(channel => state.Available.Contains(channel.Key) && (requested.Contains(channel.Key) || (position && channel == SavedChannel.Distance)))
            .TraverseM(channel => Read(channel.Key).Map(frame => (channel, frame)))
            .As()
        select frames;

    public IO<PixelFrame> Rendered(PixelPass pass)
        => (pass is PixelPass.Data { Source: ImageSource.Frame held } ? IO.pure(held.Data) : PassEncoder.Rendered(pass, Frame.Padded))
            .Bind(frame => IO.lift(Cropped(frame).Map(crop => new PixelFrame(crop.Origin, crop.Size, Frame.Frame, block => crop.Pixels.Span.CopyTo(MemoryMarshal.Cast<float, Vector4>(block))))));

    // --- [SCENES]

    public static IO<PixelExtent> Extent(RhinoDoc doc)
        => IO.lift(() => RenderPipeline.RenderSize(doc, fromRenderSources: true) switch { var size => PixelExtent.Validated(size.Width, size.Height) });

    // --- [WRITES]

    public IO<Seq<(OutputName Name, OutputPath Path)>> Saved(RhinoDoc doc, TimeProvider clock)
        => from capture in OutputCapture.Read(doc)
        let named = capture.Names([])
        from placed in Destinations.Resolve(doc, capture.Folder, capture.Stem, capture.Overwrite, OutputConvention.Default, named.Map(static held => held.Name))
        from metadata in Metadata(doc, clock)
        from written in named.Zip(placed).TraverseM(pair => pair.First.Target.FileFormat.Write(doc, this, pair.First.Target, metadata, pair.Second.Path, capture.Overwrite)).As()
        select placed;

    public static IO<FileMetadata> Metadata(RhinoDoc doc, TimeProvider clock)
        => from density in RenderSettingsSource.Read(doc, static scope => IO.lift(() => scope.Settings.ImageDpi))
        from created in IO.lift(() => clock.ToZonedClock().GetCurrentZonedDateTime().ToDateTimeOffset())
        select new FileMetadata(Session.PlugIn.Name, created, density,
            toMap(Seq(("Version", Session.PlugIn.Version), ("Id", Session.PlugIn.Id.ToString("D", CultureInfo.InvariantCulture)))));

    // --- [PIXELS]

    private Rectangle Window => Region.Map(region => region.Pixels(Frame.Frame)).IfNone(Frame.DataWindow);

    public Fin<(System.Drawing.Point Origin, PixelExtent Size, ReadOnlyMemory2D<Vector4> Pixels)> Cropped(PixelFrame padded)
        => Window switch {
            var window => PixelExtent.Validated(window.Width, window.Height).Map(extent =>
                (window.Location, extent, padded.View.Slice(window.Y + Frame.Pad.Height, window.X + Frame.Pad.Width, extent.Height, extent.Width))),
        };

    private IO<PixelFrame> Read(RenderWindow.StandardChannels channel)
        => from pixels in RenderWindowScope.Borrow(Rendering).Read(channel)
        from padded in IO.lift(Padded(pixels.Width / 4, pixels.Height))
        select new PixelFrame(default, padded, padded, block => pixels.Span.CopyTo(block));

    private Fin<PixelExtent> Padded(int width, int height)
        => Fault.Unless(width == Frame.Padded.Width && height == Frame.Padded.Height, DarkroomReason.Padded, (width, height)).Map(_ => Frame.Padded);
}
