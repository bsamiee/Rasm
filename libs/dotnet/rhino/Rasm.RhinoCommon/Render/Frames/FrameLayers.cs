using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Metal;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [MODELS] --------------------------------------------------------------------------

public enum FramePlaneKind {
    Sample,
    InverseDepth,
    Position,
}

public sealed record FramePlane<T>(FramePlaneKind Kind, ExrLayer<T> Layer) where T : notnull;

public sealed record FrameChannelLayers(RenderChannel.Standard Source, Seq<FramePlane<PixelFrame>> Planes, Seq<ExrLayer<PixelFrame>> Mattes);

public sealed record FrameLayers(RhinoDoc Document, CameraView Camera) {
    public required ChannelNaming Naming { get; init; }
    public bool ViewSpace { get; init; }
    public bool Position { get; init; }
    public Seq<RenderWindow.StandardChannels> Mattes { get; init; } = [RenderWindow.StandardChannels.ObjectIds, RenderWindow.StandardChannels.MaterialIds];
    public Option<Rectangle> Region { get; init; }
    public Gamut Working { get; init; } = Gamut.StandardRgb;

    // --- [LAYERS]

    public IO<Seq<FrameChannelLayers>> Read(IRenderedFrame frame, Option<Seq<RenderChannel>> channels = default,
        Func<RenderChannel.Standard, FramePlaneKind, bool>? includes = null)
        => from captured in IO.lift(() => Optional(frame as GradedFrame))
           let snapshot = captured.Map(static graded => graded.Source)
           from held in snapshot.Match(Some: static source => IO.pure(source.Available), None: () => frame.Channels)
           from size in frame.Size
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           let window = Region.IfNone(() => new Rectangle(System.Drawing.Point.Empty, size))
           from valid in IO.lift(Fault.Unless(RenderRegion.Fits(window, size), RhinoReason.OutOfRange, (window, size)))
           from cropped in IO.lift(PixelExtent.Validated(window.Width, window.Height))
           from read in IO.lift(Requested(held, channels))
           from registration in IO.lift(Registered(captured, window, size, read))
           let meters = (float)LengthUnit.Scale(Camera.Unit, in LengthUnit.Meters)
           from objects in IO.lift(() => captured.IsNone && read.Exists(channel => Mattes.Exists(matte => matte == channel.Channel))
               ? Objects(Document) : Seq<RhinoObject>()).OnMainThread
           from rendered in read.MapM(channel => ReadChannel(frame, snapshot, channel, (window, cropped, extent), registration, meters, objects, includes))
           select rendered;

    private IO<FrameChannelLayers> ReadChannel(IRenderedFrame frame, Option<FrameSource> snapshot, RenderChannel.Standard channel,
        (Rectangle Window, PixelExtent Cropped, PixelExtent Extent) area, (Option<Camera> View, Option<Camera> Position) registration,
        float meters, Seq<RhinoObject> objects, Func<RenderChannel.Standard, FramePlaneKind, bool>? includes)
        => from picture in Pixels(frame, snapshot, channel, area)
           let present = Mattes.Contains(channel.Channel) ? Some(Present(picture.View)) : None
           from identities in present.Match(
               Some: ids => IO.lift(() => Identified(channel.Channel, snapshot.Match(
                   Some: held => held.CapturedOwnerIds.Filter(row => row.Channel == channel.Channel).Bind(row => row.Owners.Map<(ushort Id, Owner Owner)>(id => (row.Id, id))),
                   None: () => Owners(Document, objects, channel.Channel)), ids)).OnMainThread,
               None: static () => IO.pure(Seq<(ushort Id, Option<string> Name, Vector3 Color)>()))
           from layers in IO.lift(Planes(channel, picture, meters, identities, registration.View, registration.Position))
           from samples in layers.Planes.Filter(plane => includes?.Invoke(channel, plane.Kind) ?? true)
               .MapM(plane => Rendered(plane.Layer, picture).Map(layer => new FramePlane<PixelFrame>(plane.Kind, layer)))
           from mattes in layers.Mattes.MapM(layer => Rendered(layer, picture))
           select new FrameChannelLayers(channel, samples, mattes);

    private IO<PixelFrame> Pixels(IRenderedFrame frame, Option<FrameSource> snapshot, RenderChannel.Standard channel,
        (Rectangle Window, PixelExtent Cropped, PixelExtent Extent) area) {
        PixelContent content = channel.Wireframe || channel.Channel is RenderWindow.StandardChannels.AlbedoRGB ? Light(Working) : new PixelContent.Values();
        return snapshot.Match(
            Some: source => IO.lift(source.Plane(channel.Channel).Map(plane => area.Window == plane.Window && area.Extent == plane.Extent ? plane.As(content)
                : new PixelFrame(area.Window.Location, area.Cropped, area.Extent, content, pixels => plane.View.Span
                    .Slice(area.Window.Y, area.Window.X, area.Window.Height, area.Window.Width).CopyTo(MemoryMarshal.Cast<float, Vector4>(pixels))))),
            None: () => frame.Read(channel.Channel, Some(area.Window)).Bind(pixels =>
                IO.lift(Fault.Unless(pixels.Height == area.Window.Height && pixels.Width == (long)area.Window.Width * 4,
                    RhinoReason.Mismatched, (channel, area.Window, pixels.Width, pixels.Height)))
                    .Map(_ => Framed(pixels, content, area.Cropped, area.Extent, area.Window.Location))));
    }

    private Fin<Seq<RenderChannel.Standard>> Requested(FrameChannels frame, Option<Seq<RenderChannel>> channels) {
        static bool Auxiliary(RenderChannel.Standard row) => row.Channel is not (
            RenderWindow.StandardChannels.None or RenderWindow.StandardChannels.Wireframe or RenderWindow.StandardChannels.RGB or RenderWindow.StandardChannels.RGBA);

        RenderChannel.Standard depth = new(RenderWindow.StandardChannels.DistanceFromCamera);
        return from supported in Fault.Unless(channels.ForAll(given => given.ForAll(channel => channel is RenderChannel.Standard row && Auxiliary(row))),
                   RhinoReason.Unsupported, channels)
               let asked = channels.Match(
                   Some: static given => given.Choose(static channel => channel is RenderChannel.Standard row ? Some(row) : None),
                   None: () => RenderChannel.Standards.Filter(row => Auxiliary(row) && frame.Holds(row))
                       .Filter(row => frame.Requested.Exists(id => id == row.Id) || row.Wireframe || GuideRole.Items.Any(role => role.Channel == row)))
               let read = (Position ? asked.Add(depth) : asked).Distinct().Strict()
               let missing = read.Filter(row => !frame.Holds(row))
               from available in Fault.Unless(missing.IsEmpty, RhinoReason.Missing, missing)
               select read;
    }

    private Fin<(Option<Camera> View, Option<Camera> Position)> Registered(
        Option<GradedFrame> frame, Rectangle window, Size size, Seq<RenderChannel.Standard> channels) {
        bool normals = ViewSpace && channels.Exists(static channel => channel.Channel is RenderWindow.StandardChannels.NormalXYZ);
        CameraView full = Camera with { Pixels = size };
        return from matched in Fault.Unless(!(normals || Position) || frame.ForAll(held => held.Camera.SameProjection(full.In(held.Camera.Unit))),
                   RhinoReason.Mismatched, (Camera, size))
               from view in normals ? full.Imaging.Map(Some) : Option<Camera>.None
               from position in Position ? full.Cropped(window).Bind(static camera => camera.Imaging).Map(Some) : Option<Camera>.None
               select (view, position);
    }

    private Fin<(Seq<FramePlane<PixelPass>> Planes, Seq<ExrLayer<PixelPass>> Mattes)> Planes(
        RenderChannel.Standard standard, PixelFrame frame, float meters,
        Seq<(ushort Id, Option<string> Name, Vector3 Color)> owners, Option<Camera> view, Option<Camera> registration) {
        RenderWindow.StandardChannels channel = standard.Channel;
        Option<GuideRole> role = toSeq(GuideRole.Items).Find(guide => guide.Channel == standard);
        PixelPass plane = role.Fold(PixelPass.Of(frame), (input, guide) => guide.Measured(input, frame.Size, Some(meters)));
        ExrLayer<PixelPass> layer = role.Map(guide => Naming.Guide(guide, plane, view))
            .IfNone(() => new ExrLayer<PixelPass>(channel.ToString(), plane, standard.Wireframe ? ExrChannels.Rgba : ExrChannels.V));
        Seq<FramePlane<PixelPass>> named = new FramePlane<PixelPass>(FramePlaneKind.Sample, layer).Cons(channel is RenderWindow.StandardChannels.DistanceFromCamera
            ? Seq(new FramePlane<PixelPass>(FramePlaneKind.InverseDepth, Naming.InverseDepth(plane)))
                + registration.Map(camera => new FramePlane<PixelPass>(FramePlaneKind.Position, Naming.Position(plane, camera))).ToSeq()
            : []);
        return Matted(channel, plane, owners).Map(mattes => (named, mattes));
    }

    internal readonly union Owner(RhinoObject, RenderMaterial, Guid) {
        internal Guid Id => this switch { RhinoObject item => item.Id, RenderMaterial material => material.Id, Guid id => id };
    }

    private (Option<string> Name, Color Color) Shown(RenderWindow.StandardChannels channel, Owner owner)
        => owner switch {
            RhinoObject item => (Name(item), item.Attributes.DrawColor(Document)),
            RenderMaterial material => Simulated(material),
            Guid id => (channel is RenderWindow.StandardChannels.ObjectIds
                ? Optional(Document.Objects.FindId(id)).Map(item => Shown(channel, item))
                : Optional(Document.RenderMaterials.Find(id)).Map(Simulated))
                .IfNone(() => (Some(id.ToString("D", CultureInfo.InvariantCulture)), Color.White)),
        };

    private static Fin<Seq<ExrLayer<PixelPass>>> Matted(RenderWindow.StandardChannels channel, PixelPass plane, Seq<(ushort Id, Option<string> Name, Vector3 Color)> identities)
        => toSeq(identities.GroupBy(static owner => owner.Name.IfNone(() => owner.Id.ToString(CultureInfo.InvariantCulture)), StringComparer.Ordinal))
            .Map(group => (Name: $"{channel}.{group.Key}", Colors: toMap(group.Select(static owner => (owner.Id, owner.Color)))))
            .Strict() switch {
                { IsEmpty: true } => Seq<ExrLayer<PixelPass>>(),
                var named => (Name: channel.ToString(), Colors: toMap(identities.Map(static owner => (owner.Id, owner.Color)))).Cons(named)
                    .Traverse(matte => PositionalOperation.Matte.Of(plane, matte.Colors).Map(pixels => new ExrLayer<PixelPass>(matte.Name, pixels, ExrChannels.Rgba)))
                    .As(),
            };

    private Seq<(ushort Id, Option<string> Name, Vector3 Color)> Identified(RenderWindow.StandardChannels channel, Seq<(ushort Id, Owner Owner)> owners, bool[] present)
        => toSeq(owners.AsEnumerable().Where(owner => owner.Id < present.Length && present[owner.Id])
                .GroupBy(static owner => owner.Id, owner => Shown(channel, owner.Owner))
                .OrderBy(static group => group.Key)
                .Select(static group => (Id: group.Key, Names: group.SelectMany(static shown => shown.Name.ToSeq())
                    .Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal), group.First().Color))
                .Select(owner => (owner.Id, Name: Conversions.Present(string.Join(", ", owner.Names)),
                    Color: Working.Linear(new Unicolour(ColourSpace.Rgb255, owner.Color.R, owner.Color.G, owner.Color.B)).AsVector3())))
            .Strict();

    private IO<ExrLayer<PixelFrame>> Rendered(ExrLayer<PixelPass> layer, PixelFrame registered)
        => (layer.Pixels is PixelPass.Image { Source: ImageSource.Frame held }
                ? IO.pure(held.Data)
                : PassEncoder.Rendered(layer.Pixels, registered.Size).Map(rendered => new PixelFrame(registered.Origin, registered.Size, registered.Extent,
                    rendered.Content.Encoded(new ColorEncoding(Working, new Transfer.Linear())), block => rendered.Block.CopyTo(block))))
            .Map(frame => new ExrLayer<PixelFrame>(layer.Name, frame, layer.Channels));

    // --- [PIXELS]

    internal static PixelContent Light(Gamut working) => new PixelContent.Colors(AlphaConvention.Associated, new ColorEncoding(working, new Transfer.Linear()));

    internal static PixelFrame Framed(Memory2D<float> read, PixelContent content, PixelExtent size, PixelExtent extent, System.Drawing.Point origin = default)
        => new(origin, size, extent, content, block => read.Span.CopyTo(block));

    // --- [IDENTITIES]

    internal static Seq<RhinoObject> Objects(RhinoDoc doc)
        => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
            NormalObjects = true, LockedObjects = true, ReferenceObjects = true,
        })).Strict();

    internal static Seq<(RhinoObject Item, Seq<Guid> Objects, Option<string> Name)> Members(Seq<RhinoObject> objects) {
        Func<InstanceDefinition, Seq<RhinoObject>> children = memo<InstanceDefinition, Seq<RhinoObject>>(
            static definition => Conversions.Rows(definition.GetObjects()).Strict());

        Seq<RhinoObject> Nested(RhinoObject item, HashSet<Guid> ancestors)
            => item is InstanceObject { InstanceDefinition: { } definition } && !ancestors.Contains(definition.Id)
                ? item.Cons(children(definition).Bind(child => Nested(child, ancestors.Add(definition.Id))))
                : Seq(item);

        return toSeq(objects.Bind(top => Nested(top, HashSet<Guid>()).Map(item => (Top: top, Item: item)))
            .GroupBy(static row => row.Item.Id)
            .Select(static group => (group.First().Item, toSeq(group.Select(static row => row.Top.Id).Distinct()).Strict(), Name(group.First().Top))));
    }

    internal static Seq<RenderMaterial> Materials(RhinoObject item)
        => Seq(Optional(item.GetRenderMaterial(frontMaterial: true)), Optional(item.GetRenderMaterial(frontMaterial: false))).Somes().Distinct();

    private static Option<string> Name(RhinoObject item)
        => Conversions.Present(item.Attributes.Name)
            | (item is InstanceObject { InstanceDefinition.Name: var block } ? Conversions.Present(block) : None);

    internal static Seq<(ushort Id, Owner Owner)> Owners(RhinoDoc doc, Seq<RhinoObject> objects, RenderWindow.StandardChannels channel)
        => channel switch {
            RenderWindow.StandardChannels.MaterialIds => toSeq((Conversions.Rows(doc.RenderMaterials)
                + Conversions.Rows(doc.Layers).Filter(static layer => !layer.IsDeleted).Choose(static layer => Optional(layer.RenderMaterial))
                + Members(objects).Bind(static row => Materials(row.Item))).DistinctBy(static material => material.Id))
                .Map<(ushort, Owner)>(static material => (Channeled(material), material)),
            RenderWindow.StandardChannels.ObjectIds => objects.Map<(ushort, Owner)>(static found => (Channeled(found.Id), found)),
            _ => [],
        };

    internal static ushort Channeled(RhinoDoc doc, Guid owner) => Optional(doc.RenderMaterials.Find(owner)).Map(Channeled).IfNone(() => Channeled(owner));

    private static ushort Channeled(RenderMaterial material) => (ushort)(material.RenderHash & short.MaxValue);

    private static ushort Channeled(Guid found) => (ushort)(RhinoMath.CRC32(0u, found.ToByteArray()) & short.MaxValue);

    private static (Option<string> Name, Color Color) Simulated(RenderMaterial material) {
        using Material simulated = material.ToMaterial(RenderTexture.TextureGeneration.Skip);
        return (Conversions.Present(material.Name), simulated.DiffuseColor);
    }

    private static bool[] Present(ReadOnlyMemory2D<Vector4> ids) {
        bool[] present = new bool[short.MaxValue + 1];
        ParallelHelper.For2D(..ids.Height, ..ids.Width, new Marking(ids, present));
        return present;
    }

    private readonly struct Marking(ReadOnlyMemory2D<Vector4> ids, bool[] present) : IAction2D {
        public void Invoke(int i, int j) {
            switch (ids.Span[i, j].X) {
                case >= 0f and <= short.MaxValue and var id when float.IsInteger(id) && !Volatile.Read(ref present[(int)id]):
                    Volatile.Write(ref present[(int)id], true);
                    break;
            }
        }
    }
}
