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
using SuperLinq;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

public enum FramePlaneKind {
    Sample,
    InverseDepth,
    Position,
}

public sealed record FramePlane<T>(FramePlaneKind Kind, ExrLayer<T> Layer) where T : notnull;

public sealed record FrameChannelLayers(RenderChannel.Standard Source, Seq<FramePlane<PixelFrame>> Planes, Seq<ExrLayer<PixelFrame>> Mattes);

public sealed record FrameLayers(RhinoDoc Document, CameraView Camera) {
    internal readonly union Owner(RhinoObject, RenderMaterial, Guid) {
        internal Guid Id => this switch { RhinoObject item => item.Id, RenderMaterial material => material.Id, Guid id => id };
    }

    public required ChannelNaming Naming { get; init; }
    public bool ViewSpace { get; init; }
    public bool Position { get; init; }
    public Seq<RenderWindow.StandardChannels> Mattes { get; init; } = [RenderWindow.StandardChannels.ObjectIds, RenderWindow.StandardChannels.MaterialIds];
    public Option<Rectangle> Region { get; init; }
    public Gamut Working { get; init; } = Gamut.StandardRgb;

    // --- [READING]

    public IO<Seq<FrameChannelLayers>> Read(IRenderedFrame frame, Option<Seq<RenderChannel>> channels = default,
        Func<RenderChannel.Standard, FramePlaneKind, bool>? includes = null)
        => from source in IO.lift(() => frame.Source)
           from held in source.Channels
           from size in source.Size
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from window in IO.lift(RenderRegion.Within(size, Region))
           from cropped in IO.lift(PixelExtent.Validated(window.Width, window.Height))
           from read in IO.lift(Requested(held, channels))
           from registration in IO.lift(Registered(frame.View, window, size, read))
           let meters = (float)LengthUnit.Scale(Camera.Unit, in LengthUnit.Meters)
           from objects in IO.lift(() => source is not FrameSource && read.Exists(channel => Mattes.Exists(matte => matte == channel.Channel))
               ? Objects(Document) : Seq<RhinoObject>()).OnMainThread
           from rendered in read.MapM(channel => ReadChannel(source, channel, (window, cropped, extent), registration, meters, objects, includes))
           select rendered;

    private IO<FrameChannelLayers> ReadChannel(IRenderedFrame frame, RenderChannel.Standard channel,
        (Rectangle Window, PixelExtent Cropped, PixelExtent Extent) area, (Option<Camera> View, Option<Camera> Position) registration,
        float meters, Seq<RhinoObject> objects, Func<RenderChannel.Standard, FramePlaneKind, bool>? includes)
        => from picture in ReadPlane(frame, channel, channel.Wireframe || channel.Channel is RenderWindow.StandardChannels.AlbedoRGB ? Light(Working) : new PixelContent.Values(),
               area.Cropped, area.Extent, area.Window)
           let present = Mattes.Exists(matte => matte == channel.Channel) ? Some(Present(picture.View)) : None
           from identities in present.Match(
               Some: ids => IO.lift(() => Identified(channel.Channel, frame is FrameSource held
                   ? held.CapturedOwnerIds.Filter(row => row.Channel == channel.Channel).Bind(row => row.Owners.Map<(ushort Id, Owner Owner)>(id => (row.Id, id)))
                   : Owners(Document, objects, channel.Channel), ids)).OnMainThread,
               None: static () => IO.pure(Seq<(ushort Id, Option<string> Name, Vector3 Color)>()))
           from layers in IO.lift(Planes(channel, picture, meters, identities, registration.View, registration.Position))
           from samples in layers.Planes.Filter(plane => includes?.Invoke(channel, plane.Kind) ?? true)
               .MapM(plane => Rendered(plane.Layer, picture).Map(layer => new FramePlane<PixelFrame>(plane.Kind, layer)))
           from mattes in layers.Mattes.MapM(layer => Rendered(layer, picture))
           select new FrameChannelLayers(channel, samples, mattes);

    internal static IO<PixelFrame> ReadPlane(IRenderedFrame frame, RenderChannel.Standard channel, PixelContent content,
        PixelExtent size, PixelExtent extent, Rectangle region) {
        System.Drawing.Point origin = size == extent ? default : region.Location;
        return frame is FrameSource source
            ? IO.lift(source.Plane(channel.Channel).Map(plane => region == plane.Window && extent == plane.Extent ? plane.As(content)
                : new PixelFrame(origin, size, extent, content, pixels => plane.View.Span
                    .Slice(region.Y, region.X, region.Height, region.Width).CopyTo(MemoryMarshal.Cast<float, Vector4>(pixels)))))
            : from pixels in frame.Read(channel.Channel, region)
              from aligned in guard<Error>(pixels.Height == size.Height && pixels.Width == size.Width * 4,
                  () => Fault.Of(RhinoReason.Mismatched, (channel, size, pixels.Width, pixels.Height)))
              select Framed(pixels, content, size, extent, origin);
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
        Option<CameraView> frame, Rectangle window, Size size, Seq<RenderChannel.Standard> channels) {
        bool normals = ViewSpace && channels.Exists(static channel => channel.Channel is RenderWindow.StandardChannels.NormalXYZ);
        CameraView full = Camera with { Pixels = size };
        return from matched in Fault.Unless(!(normals || Position) || frame.ForAll(held => held.SameProjection(full.In(held.Unit))),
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
        PixelPass plane = role.Fold(PixelPass.Of(frame.Rebased()), (input, guide) => guide.Measured(input, frame.Size, Some(meters)));
        ExrLayer<PixelPass> layer = role.Map(guide => Naming.Guide(guide, plane, view))
            .IfNone(() => new ExrLayer<PixelPass>(channel.ToString(), plane, standard.Wireframe ? ExrChannels.Rgba : ExrChannels.V));
        Seq<FramePlane<PixelPass>> named = new FramePlane<PixelPass>(FramePlaneKind.Sample, layer).Cons(channel is RenderWindow.StandardChannels.DistanceFromCamera
            ? Seq(new FramePlane<PixelPass>(FramePlaneKind.InverseDepth, Naming.InverseDepth(plane)))
                + registration.Map(camera => new FramePlane<PixelPass>(FramePlaneKind.Position, Naming.Position(plane, camera))).ToSeq()
            : []);
        return role.Traverse(guide => Naming.Mattes(guide, plane, owners)).As().Map(mattes => (named, mattes.IfNone([])));
    }

    private IO<ExrLayer<PixelFrame>> Rendered(ExrLayer<PixelPass> layer, PixelFrame registered)
        => (layer.Pixels is PixelPass.Image
                ? IO.pure(registered)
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

        return toSeq(objects.AsEnumerable().SelectMany(top => SuperEnumerable.TraverseDepthFirst((Item: top, Ancestors: HashSet<Guid>()), row =>
                row.Item is InstanceObject { InstanceDefinition: { } definition } && !row.Ancestors.Contains(definition.Id)
                    ? children(definition).Map(child => (Item: child, Ancestors: row.Ancestors.Add(definition.Id))) : [])
                .Select(row => (Top: top, row.Item)))
            .GroupBy(static row => row.Item.Id)
            .Select(static group => (group.First().Item, toSeq(group.Select(static row => row.Top.Id).Distinct()).Strict(), Name(group.First().Top)))).Strict();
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

    private static ushort Channeled(RenderMaterial material) => (ushort)(material.RenderHashExclude(CrcRenderHashFlags.ExcludeLinearWorkflow, "") & short.MaxValue);

    private static ushort Channeled(Guid found) => (ushort)(RhinoMath.CRC32(0u, found.ToByteArray()) & short.MaxValue);

    private Seq<(ushort Id, Option<string> Name, Vector3 Color)> Identified(RenderWindow.StandardChannels channel, Seq<(ushort Id, Owner Owner)> owners, bool[] present)
        => toSeq(owners.AsEnumerable().Where(owner => present[owner.Id])
                .GroupBy(static owner => owner.Id, owner => Shown(channel, owner.Owner))
                .OrderBy(static group => group.Key)
                .Select(static group => (Id: group.Key, Names: group.SelectMany(static shown => shown.Name.ToSeq())
                    .Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal), group.First().Color))
                .Select(owner => (owner.Id, Name: Conversions.Present(string.Join(", ", owner.Names)),
                    Color: Working.Linear(new Unicolour(ColourSpace.Rgb255, owner.Color.R, owner.Color.G, owner.Color.B)).AsVector3())))
            .Strict();

    private (Option<string> Name, Color Color) Shown(RenderWindow.StandardChannels channel, Owner owner)
        => owner switch {
            RhinoObject item => (Name(item), item.Attributes.DrawColor(Document)),
            RenderMaterial material => Simulated(material),
            Guid id => (channel is RenderWindow.StandardChannels.ObjectIds
                ? Optional(Document.Objects.FindId(id)).Map(item => Shown(channel, item))
                : Optional(Document.RenderMaterials.Find(id)).Map(Simulated))
                .IfNone(() => (Some(id.ToString("D", CultureInfo.InvariantCulture)), Color.White)),
        };

    private static (Option<string> Name, Color Color) Simulated(RenderMaterial material) {
        using Material simulated = material.ToMaterial(RenderTexture.TextureGeneration.Skip);
        return (Conversions.Present(material.Name), simulated.DiffuseColor);
    }

    private static bool[] Present(ReadOnlyMemory2D<Vector4> ids) {
        bool[] present = new bool[ushort.MaxValue + 1];
        ParallelHelper.For2D(..ids.Height, ..ids.Width, new Marking(ids, id => !Volatile.Read(ref present[id]), id => Volatile.Write(ref present[id], true)));
        return present;
    }

    private readonly struct Marking(ReadOnlyMemory2D<Vector4> ids, Func<ushort, bool> missing, Action<ushort> mark) : IAction2D {
        public void Invoke(int i, int j) => RenderOwnerId.Decoded(ids.Span[i, j].X).Filter(missing).Iter(mark);
    }
}
