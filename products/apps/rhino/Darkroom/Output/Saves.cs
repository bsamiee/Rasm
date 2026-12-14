using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Helpers;
using Darkroom.Chain;
using Darkroom.Queue;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Metal;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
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
        Some<Func<RhinoDoc, Func<ushort, bool>, Seq<IdentitySource>>>(static (document, shown) => toSeq(document.RenderMaterials)
            .Map(static material => (Id: (ushort)(material.RenderHash & IdMask), Material: material)).Filter(owner => shown(owner.Id)).Map(static owner => {
                using Material simulated = owner.Material.ToMaterial(RenderTexture.TextureGeneration.Skip);
                return new IdentitySource(owner.Id, Conversions.Present(owner.Material.Name), Light(simulated.DiffuseColor));
            }).Strict()),
        associated: false,
        static (name, plane, _, _) => Seq(new ExrLayer<PixelPass>(name, plane, ExrChannels.V)));
    public static readonly SavedChannel ObjectIds = new(RenderWindow.StandardChannels.ObjectIds, "IndexOB",
        Some<Func<RhinoDoc, Func<ushort, bool>, Seq<IdentitySource>>>(static (document, shown) => toSeq(document.Objects.GetObjectList(ObjectType.AnyObject))
            .Map(static found => (Id: (ushort)(RhinoMath.CRC32(0u, found.Id.ToByteArray()) & IdMask), found.Attributes)).Filter(owner => shown(owner.Id))
            .Map(owner => new IdentitySource(owner.Id, Conversions.Present(owner.Attributes.Name), Light(owner.Attributes.DrawColor(document)))).Strict()),
        associated: false,
        static (name, plane, _, _) => Seq(new ExrLayer<PixelPass>(name, plane, ExrChannels.V)));
    public static readonly SavedChannel WireframePoints = Wireframe(RenderWindow.StandardChannels.WireframePointsRGBA);
    public static readonly SavedChannel WireframeIsocurves = Wireframe(RenderWindow.StandardChannels.WireframeIsocurvesRGBA);
    public static readonly SavedChannel WireframeCurves = Wireframe(RenderWindow.StandardChannels.WireframeCurvesRGBA);
    public static readonly SavedChannel WireframeAnnotations = Wireframe(RenderWindow.StandardChannels.WireframeAnnotationsRGBA);

    public string PartName { get; }

    public Option<Func<RhinoDoc, Func<ushort, bool>, Seq<IdentitySource>>> Sources { get; }

    private readonly bool _associated;

    [UseDelegateFromConstructor]
    public partial Seq<ExrLayer<PixelPass>> Layers(string name, PixelPass plane, LayerReader reader, Option<Camera> camera);

    private static SavedChannel Wireframe(RenderWindow.StandardChannels channel)
        => new(channel, channel.ToString(), None, associated: true, static (name, plane, _, _) => Seq(new ExrLayer<PixelPass>(name, plane, ExrChannels.Rgba)));

    private static Vector3 Light(Color color) => ChainScene.Working.Gamut.Linear(new Unicolour(ColourSpace.Rgb255, color.R, color.G, color.B)).AsVector3();

    // --- [PLANES]

    public PixelPass Plane(PixelFrame frame)
        => new PixelPass.Data(new ImageSource.Frame(frame)) switch {
            var read when _associated => new PixelPass.Positional(read, new PositionalOperation.Unpremultiply()),
            var read => toSeq(GuideRole.Items).Find(role => role.Channel == Key).Map(role => role.Measured(read, frame.Size, None)).IfNone(read),
        };

    // --- [IDENTITIES]

    public Fin<Seq<IdentitySource>> Identified(RhinoDoc doc, SaveSource source, PixelFrame ids)
        => Sources.Traverse(sources => source.Cropped(ids).Map(static crop => Present(crop.Pixels)).Map(present =>
            toSeq(sources(doc, id => present[id]).GroupBy(static owner => owner.Id).OrderBy(static owners => owners.Key).Select(static owners => owners.First() with {
                Name = Conversions.Present(string.Join(", ", owners.SelectMany(static owner => owner.Name.ToSeq()))),
            })).Strict())).As().Map(static found => found.IfNone([]));

    private static bool[] Present(ReadOnlyMemory2D<Vector4> ids) {
        bool[] present = new bool[ushort.MaxValue + 1];
        ParallelHelper.For2D(..ids.Height, ..ids.Width, new Marking(ids, present));
        return present;
    }

    private readonly struct Marking(ReadOnlyMemory2D<Vector4> ids, bool[] present) : IAction2D {
        public void Invoke(int i, int j) => Marked(ref present[ushort.CreateSaturating(ids.Span[i, j].X)]);

        private static bool Marked(ref bool present) => present || (present = true);
    }
}

internal sealed record SaveSource(RenderWindow Rendering, ChainScene Scene, OverscanFrame Frame, Option<RenderRegion> Region) {

    // --- [STATE]

    private readonly AtomHashMap<Option<RenderWindow.StandardChannels>, PixelFrame> _frames = AtomHashMap<Option<RenderWindow.StandardChannels>, PixelFrame>();

    private Rectangle Window { get; } = Region.Map(region => region.Pixels(Frame.Frame)).IfNone(Frame.DataWindow);

    // --- [FRAMES]

    public IO<PixelFrame> Linear
        => Held(RenderWindow.StandardChannels.RGBA, Read(RenderWindow.StandardChannels.RGBA).Bind(read =>
            Rendered(new PixelPass.Positional(new PixelPass.Data(new ImageSource.Frame(read)), new PositionalOperation.Unpremultiply()))));

    public IO<(PixelFrame Frame, Option<ColorEncoding> Encoding)> Formed(OutputDepth depth)
        => depth.Levels.IsSome
            ? Held(None, Displayed).Map(static frame => (frame, Option<ColorEncoding>.None))
            : Linear.Map(static frame => (frame, Some(ChainScene.Working)));

    public IO<Seq<(SavedChannel Channel, PixelFrame Frame)>> Channels(bool position)
        => from state in RenderWindowScope.Borrow(Rendering).ChannelState()
           let requested = toHashSet(state.Requested)
           from frames in toSeq(SavedChannel.Items)
               .Filter(channel => state.Available.Contains(channel.Key) && (requested.Contains(channel.Key) || (position && channel == SavedChannel.Distance)))
               .TraverseM(channel => Held(channel.Key, Read(channel.Key)).Map(frame => (channel, frame)))
               .As()
           select frames;

    public IO<PixelFrame> Rendered(PixelPass pass)
        => (pass is PixelPass.Data { Source: ImageSource.Frame held } ? IO.pure(held.Data) : PassEncoder.Rendered(pass, Frame.Padded))
            .Bind(frame => IO.lift(Cropped(frame).Map(crop => new PixelFrame(crop.Origin, crop.Size, Frame.Frame, block => crop.Pixels.Span.CopyTo(MemoryMarshal.Cast<float, Vector4>(block))))));

    // --- [SCENES]

    public static IO<PixelExtent> Extent(RhinoDoc doc)
        => IO.lift(() => RenderPipeline.RenderSize(doc, fromRenderSources: true)).Bind(static size => IO.lift(PixelExtent.Validated(size.Width, size.Height)));

    public static IO<FileMetadata> Metadata(RhinoDoc doc, TimeProvider clock)
        => from density in RenderSettingsSource.Read(doc, static scope => IO.lift(() => scope.Settings.ImageDpi))
           from created in IO.lift(() => clock.ToZonedClock().GetCurrentZonedDateTime().ToDateTimeOffset())
           select new FileMetadata(Session.PlugIn.Name, created, density,
               toMap(Seq(("Version", Session.PlugIn.Version), ("Id", Session.PlugIn.Id.ToString("D", CultureInfo.InvariantCulture)))));

    // --- [PIXELS]

    public Fin<(System.Drawing.Point Origin, PixelExtent Size, ReadOnlyMemory2D<Vector4> Pixels)> Cropped(PixelFrame padded)
        => PixelExtent.Validated(Window.Width, Window.Height).Map(extent =>
            (Window.Location, extent, padded.View.Slice(Window.Y + Frame.Pad.Height, Window.X + Frame.Pad.Width, extent.Height, extent.Width)));

    private IO<PixelFrame> Displayed
        => (from bitmap in use(Products.Of(Rendering.GetBitmap))
            from padded in IO.lift(Padded(bitmap.Width, bitmap.Height))
            from extent in IO.lift(PixelExtent.Validated(Window.Width, Window.Height))
            from pixels in use(() => bitmap.Clone(new Rectangle(Window.Location + Frame.Pad, Window.Size), PixelFormat.Format32bppArgb))
            from read in use(IO.lift(() => pixels.LockBits(new(default, pixels.Size), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb)),
                    locked => IO.lift(() => pixels.UnlockBits(locked)))
                .Bind(data => IO.lift(() => PixelFrame.From(data.Scan0, data.Stride, Window.Location, extent, Frame.Frame, PixelLayout.Bgra32))).Bracket()
            select read).Bracket();

    private IO<PixelFrame> Held(Option<RenderWindow.StandardChannels> plane, IO<PixelFrame> read)
        => IO.lift(() => _frames.Find(plane)).Bind(found => found.Match(
            Some: IO.pure,
            None: () => read.Bind(frame => IO.lift(() => _frames.AddOrUpdate(plane, frame)).Map(_ => frame))));

    private IO<PixelFrame> Read(RenderWindow.StandardChannels channel)
        => from pixels in RenderWindowScope.Borrow(Rendering).Read(channel)
           from padded in IO.lift(Padded(pixels.Width / 4, pixels.Height))
           select new PixelFrame(default, padded, padded, block => pixels.Span.CopyTo(block));

    private Fin<PixelExtent> Padded(int width, int height)
        => Fault.Unless(width == Frame.Padded.Width && height == Frame.Padded.Height, DarkroomReason.Padded, (width, height)).Map(_ => Frame.Padded);
}
