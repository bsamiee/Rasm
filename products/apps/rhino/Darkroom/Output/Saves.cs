using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Helpers;
using Darkroom.Chain;
using Darkroom.Queue;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Metal;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.Traversals;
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

    public static readonly SavedChannel Distance = new(RenderWindow.StandardChannels.DistanceFromCamera, "Depth", None, new PixelContent.Values(),
        static (_, plane, reader, _) => Seq(
            reader.Naming.Depth(plane), new ExrLayer<PixelPass>("InverseDepth", new PixelPass.Positional(plane, new PositionalOperation.Reciprocal()), ExrChannels.Z)));
    public static readonly SavedChannel Normals = new(RenderWindow.StandardChannels.NormalXYZ, "Normal", None, new PixelContent.Values(),
        static (name, plane, reader, camera) => Seq(reader.Naming.Normals(name, plane, camera.Filter(_ => reader.View))));
    public static readonly SavedChannel Albedo = Plain(RenderWindow.StandardChannels.AlbedoRGB, "DiffCol", ExrChannels.Rgb);
    public static readonly SavedChannel MaterialIds = Plain(RenderWindow.StandardChannels.MaterialIds, "IndexMA", ExrChannels.V, static document => toSeq(document.RenderMaterials)
        .Map(static material => (material.RenderHash, fun(() => {
            using Material simulated = material.ToMaterial(RenderTexture.TextureGeneration.Skip);
            return (material.Name, simulated.DiffuseColor);
        }))));
    public static readonly SavedChannel ObjectIds = Plain(RenderWindow.StandardChannels.ObjectIds, "IndexOB", ExrChannels.V, static document => toSeq(document.Objects.GetObjectList(ObjectType.AnyObject))
        .Map(found => (RhinoMath.CRC32(0u, found.Id.ToByteArray()), fun(() => (found.Attributes.Name, found.Attributes.DrawColor(document))))));
    public static readonly SavedChannel WireframePoints = Wireframe(RenderWindow.StandardChannels.WireframePointsRGBA);
    public static readonly SavedChannel WireframeIsocurves = Wireframe(RenderWindow.StandardChannels.WireframeIsocurvesRGBA);
    public static readonly SavedChannel WireframeCurves = Wireframe(RenderWindow.StandardChannels.WireframeCurvesRGBA);
    public static readonly SavedChannel WireframeAnnotations = Wireframe(RenderWindow.StandardChannels.WireframeAnnotationsRGBA);

    public string PartName { get; }

    public Option<Func<RhinoDoc, Seq<(uint Hash, Func<(string Name, Color Color)> Shown)>>> Sources { get; }

    public PixelContent Content { get; }

    [UseDelegateFromConstructor]
    public partial Seq<ExrLayer<PixelPass>> Layers(string name, PixelPass plane, LayerReader reader, Option<Camera> camera);

    private static SavedChannel Wireframe(RenderWindow.StandardChannels channel) => Plain(channel, channel.ToString(), ExrChannels.Rgba);

    private static SavedChannel Plain(
        RenderWindow.StandardChannels channel, string part, ExrChannels layout, Func<RhinoDoc, Seq<(uint Hash, Func<(string Name, Color Color)> Shown)>>? sources = null)
        => new(channel, part, Optional(sources), layout == ExrChannels.V ? new PixelContent.Values() : SaveSource.Light, (name, plane, _, _) => Seq(new ExrLayer<PixelPass>(name, plane, layout)));

    // --- [PLANES]

    public PixelPass Plane(PixelFrame frame)
        => toSeq(GuideRole.Items).Find(role => role.Channel == Key).Map(role => role.Measured(PixelPass.Of(frame), frame.Size, None)).IfNone(() => PixelPass.Of(frame));

    // --- [IDENTITIES]

    public Fin<Seq<IdentitySource>> Identified(RhinoDoc doc, SaveSource source, PixelFrame ids)
        => Sources.Traverse(sources => source.Cropped(ids).Map(static crop => Present(crop.Pixels)).Map(present => toSeq(
            sources(doc).AsEnumerable().Select(static owner => (Id: (ushort)(owner.Hash & IdMask), owner.Shown)).Where(owner => present[owner.Id])
                .GroupBy(static owner => owner.Id, static owner => owner.Shown()).OrderBy(static owners => owners.Key)
                .Select(static owners => {
                    (System.Collections.Generic.IEnumerable<string> names, Color color) = (owners.SelectMany(static owner => Conversions.Present(owner.Name).ToSeq()), owners.First().Color);
                    return new IdentitySource(
                        owners.Key, Conversions.Present(string.Join(", ", names)), ChainScene.Working.Gamut.Linear(new Unicolour(ColourSpace.Rgb255, color.R, color.G, color.B)).AsVector3());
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

    public static PixelContent Light { get; } = new PixelContent.Colors(AlphaConvention.Associated, ChainScene.Working);

    public IO<PixelFrame> Linear
        => Held(RenderWindow.StandardChannels.RGBA, Read(RenderWindow.StandardChannels.RGBA, Light).Bind(read => Rendered(PixelPass.Of(read))));

    public IO<PixelFrame> Formed(OutputDepth depth) => depth.Levels.IsSome ? Held(None, Displayed) : Linear;

    public IO<Seq<(SavedChannel Channel, PixelFrame Frame)>> Channels(bool position)
        => from state in RenderWindowScope.Borrow(Rendering).ChannelState()
           let requested = toHashSet(state.Requested)
           from frames in toSeq(SavedChannel.Items)
               .Filter(channel => state.Available.Contains(channel.Key) && (requested.Contains(channel.Key) || (position && channel == SavedChannel.Distance)))
               .MapM(channel => Held(channel.Key, Read(channel.Key, channel.Content)).Map(frame => (channel, frame)))
           select frames;

    public IO<PixelFrame> Rendered(PixelPass pass)
        => (pass is PixelPass.Image { Source: ImageSource.Frame held }
            ? IO.pure(held.Data)
            : PassEncoder.Rendered(pass, Frame.Padded).Map(static frame => frame.As(frame.Content.Encoded(ChainScene.Working))))
            .Bind(frame => IO.lift(Cropped(frame).Map(crop => new PixelFrame(crop.Origin, crop.Size, Frame.Frame, frame.Content, block => crop.Pixels.Span.CopyTo(MemoryMarshal.Cast<float, Vector4>(block))))));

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
                .Bind(data => IO.lift(() => PixelFrame.From(data.Scan0, data.Stride, Window.Location, extent, Frame.Frame, PixelLayout.Bgra32, new PixelContent.Colors(AlphaConvention.Straight, ChainScene.Display.Encoding)))).Bracket()
            select read).Bracket();

    private IO<PixelFrame> Held(Option<RenderWindow.StandardChannels> plane, IO<PixelFrame> read)
        => IO.lift(() => _frames.Find(plane)).Bind(found => found.Match(
            Some: IO.pure,
            None: () => read.Bind(frame => IO.lift(() => _frames.AddOrUpdate(plane, frame)).Map(_ => frame))));

    private IO<PixelFrame> Read(RenderWindow.StandardChannels channel, PixelContent content)
        => from pixels in RenderWindowScope.Borrow(Rendering).Read(channel)
           from padded in IO.lift(Padded(pixels.Width / 4, pixels.Height))
           select new PixelFrame(default, padded, padded, content, block => pixels.Span.CopyTo(block));

    private Fin<PixelExtent> Padded(int width, int height)
        => Fault.Unless(width == Frame.Padded.Width && height == Frame.Padded.Height, DarkroomReason.Padded, (width, height)).Map(_ => Frame.Padded);
}
