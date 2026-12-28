using System.ComponentModel;
using System.Drawing;
using System.Globalization;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Metal;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

public enum FramePlaneKind {
    Sample,
    InverseDepth,
    Position,
}

public sealed record FramePlane<T>(FramePlaneKind Kind, ExrLayer<T> Layer) where T : notnull;

public sealed record FrameChannelLayers(RenderChannel.Standard Source, Seq<FramePlane<PixelStream>> Planes, Seq<ExrLayer<PixelStream>> Mattes);

public sealed record FrameLayers(RhinoDoc Document, CameraView Camera) {
    public required ChannelNaming Naming { get; init; }
    public bool ViewSpace { get; init; }
    public bool Position { get; init; }
    public Seq<RenderWindow.StandardChannels> Mattes { get; init; } = [RenderWindow.StandardChannels.ObjectIds, RenderWindow.StandardChannels.MaterialIds];
    public Option<Rectangle> Region { get; init; }
    public Gamut Working { get; init; } = Gamut.StandardRgb;

    // --- [READING]

    [Description("Layers of each channel, read a part at a time and placed where they lie in the whole picture")]
    public IO<Seq<FrameChannelLayers>> Read(IRenderedFrame frame, Option<Seq<RenderChannel>> channels = default,
        Func<RenderChannel.Standard, FramePlaneKind, bool>? includes = null)
        => from source in IO.lift(() => frame.Source)
           from held in source.Channels
           from size in source.Size
           from window in IO.lift(RenderRegion.Within(size, Region))
           from read in IO.lift(Requested(held, channels))
           from view in IO.lift(Registered(frame.View, size, read))
           from owners in RenderOwnerId.Of(source.Owners, Some(Document), Mattes.Filter(matte => read.Exists(channel => channel.Channel == matte)).Strict())
           from rendered in read.MapM(channel => ReadChannel(source, channel, window, Camera with { Pixels = size }, view, owners.Filter(row => row.Channel == channel.Channel).Strict(), includes))
           select rendered;

    private IO<FrameChannelLayers> ReadChannel(IRenderedFrame frame, RenderChannel.Standard channel, Rectangle window, CameraView full, Option<Camera> view,
        Seq<RenderOwnerId> owners, Func<RenderChannel.Standard, FramePlaneKind, bool>? includes) {
        PixelContent content = channel.Wireframe || channel.Channel is RenderWindow.StandardChannels.AlbedoRGB ? FramePlanes.Light(Working) : new PixelContent.Values();
        float meters = (float)LengthUnit.Scale(Camera.Unit, in LengthUnit.Meters);
        return from stream in frame.Stream(channel, content)
               let plane = PixelStream.Together(stream.Extent, window, [content], region => stream.Read(region).Map(static part => Seq(part)))[0]
               from identities in owners.IsEmpty
                   ? IO.pure(Seq<(ushort Id, Option<string> Name, Vector3 Color)>())
                   : Present(plane).Bind(present => IO.lift(() => Identified(owners, present)).OnMainThread)
               from single in IO.lift(PixelExtent.Validated(1, 1))
               from named in IO.lift(At(new PixelFrame(window.Location, single, plane.Extent, content, static block => block.Clear()), identities))
               select new FrameChannelLayers(channel,
                   named.Planes.Map((row, index) => (Plane: row, Index: index)).Filter(row => includes?.Invoke(channel, row.Plane.Kind) ?? true)
                       .Map(row => new FramePlane<PixelStream>(row.Plane.Kind, Streamed(plane, row.Plane.Layer, part => At(part, identities).Map(layers => layers.Planes[row.Index].Layer.Pixels)))).Strict(),
                   named.Mattes.Map((layer, index) => Streamed(plane, layer, part => At(part, identities).Map(layers => layers.Mattes[index].Pixels))).Strict());

        Fin<(Seq<FramePlane<Picture>> Planes, Seq<ExrLayer<Picture>> Mattes)> At(PixelFrame part, Seq<(ushort Id, Option<string> Name, Vector3 Color)> identities)
            => (Position ? full.Cropped(part.Window).Bind(static camera => camera.Imaging).Map(Some) : Option<Camera>.None)
                .Bind(registration => Planes(channel, part, meters, identities, view, registration));
    }

    private ExrLayer<PixelStream> Streamed(PixelStream plane, ExrLayer<Picture> layer, Func<PixelFrame, Fin<Picture>> picture) {
        bool unchanged = layer.Pixels is Picture.Image;
        PixelContent content = unchanged ? plane.Content : layer.Pixels.Content.Encoded(new ColorEncoding(Working, new Transfer.Linear()));
        return layer.Map(_ => unchanged ? plane : plane with {
            Content = content,
            Read = region => from part in plane.Read(region)
                             from pass in IO.lift(picture(part))
                             from renderer in MetalRenderer.Default
                             from rendered in renderer.Rendered(pass, part.Size)
                             select new PixelFrame(part.Origin, part.Size, part.Extent, content, block => rendered.Block.CopyTo(block)),
        });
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
                       .Filter(row => frame.Requested.Exists(id => id == row.Id) || row.Wireframe || RenderGuide.Items.Any(role => role.Channel == row)))
               let read = (Position ? asked.Add(depth) : asked).Distinct().Strict()
               let missing = read.Filter(row => !frame.Holds(row))
               from available in Fault.Unless(missing.IsEmpty, RhinoReason.Missing, missing)
               select read;
    }

    private Fin<Option<Camera>> Registered(Option<CameraView> frame, Size size, Seq<RenderChannel.Standard> channels) {
        bool normals = ViewSpace && channels.Exists(static channel => channel.Channel is RenderWindow.StandardChannels.NormalXYZ);
        CameraView full = Camera with { Pixels = size };
        return from matched in Fault.Unless(!(normals || Position) || frame.ForAll(held => held.SameProjection(full.In(held.Unit))),
                   RhinoReason.Mismatched, (Camera, size))
               from view in normals ? full.Imaging.Map(Some) : Option<Camera>.None
               select view;
    }

    private Fin<(Seq<FramePlane<Picture>> Planes, Seq<ExrLayer<Picture>> Mattes)> Planes(
        RenderChannel.Standard standard, PixelFrame frame, float meters,
        Seq<(ushort Id, Option<string> Name, Vector3 Color)> owners, Option<Camera> view, Option<Camera> registration) {
        RenderWindow.StandardChannels channel = standard.Channel;
        Option<RenderGuide> role = toSeq(RenderGuide.Items).Find(guide => guide.Channel == standard);
        Picture plane = role.Fold(Picture.Of(frame.Rebased()), (input, guide) => guide.Plane.Measured(input, frame.Size, Some(meters)));
        ExrLayer<Picture> layer = role.Map(guide => Naming.Guide(guide.Plane, plane, view))
            .IfNone(() => new ExrLayer<Picture>(channel.ToString(), plane, standard.Wireframe ? ExrChannels.Rgba : ExrChannels.V));
        Seq<FramePlane<Picture>> named = new FramePlane<Picture>(FramePlaneKind.Sample, layer).Cons(channel is RenderWindow.StandardChannels.DistanceFromCamera
            ? Seq(new FramePlane<Picture>(FramePlaneKind.InverseDepth, Naming.InverseDepth(plane)))
                + registration.Map(camera => new FramePlane<Picture>(FramePlaneKind.Position, Naming.Position(plane, camera))).ToSeq()
            : []);
        return role.Traverse(guide => Naming.Mattes(guide.Plane, plane, owners)).As().Map(mattes => (named, mattes.IfNone([])));
    }

    // --- [IDENTITIES]

    private Seq<(ushort Id, Option<string> Name, Vector3 Color)> Identified(Seq<RenderOwnerId> owners, bool[] present)
        => toSeq(owners.Filter(owner => present[owner.Id]).Bind(owner => owner.Owners.Map(id => (owner.Id, Shown: Shown(owner.Channel, id))))
                .GroupBy(static owner => owner.Id, static owner => owner.Shown)
                .OrderBy(static group => group.Key)
                .Select(static group => (Id: group.Key, Names: group.SelectMany(static shown => shown.Name.ToSeq())
                    .Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal), group.First().Color))
                .Select(owner => (owner.Id, Name: Conversions.Present(string.Join(", ", owner.Names)),
                    Color: Working.Linear(new Unicolour(ColourSpace.Rgb255, owner.Color.R, owner.Color.G, owner.Color.B)).AsVector3())))
            .Strict();

    private (Option<string> Name, Color Color) Shown(RenderWindow.StandardChannels channel, Guid owner)
        => (channel is RenderWindow.StandardChannels.ObjectIds
                ? Optional(Document.Objects.FindId(owner)).Map(item => (SceneMember.Named(item), item.Attributes.DrawColor(Document)))
                : Optional(Document.RenderMaterials.Find(owner)).Map(Simulated))
            .IfNone(() => (Some(owner.ToString("D", CultureInfo.InvariantCulture)), Color.White));

    private static (Option<string> Name, Color Color) Simulated(RenderMaterial material) {
        using Material simulated = material.ToMaterial(RenderTexture.TextureGeneration.Skip);
        return (Conversions.Present(material.Name), simulated.DiffuseColor);
    }

    private static IO<bool[]> Present(PixelStream ids) {
        int rows = int.Max(1, (1 << 24) / ids.Window.Width);
        return IO.lift(static () => new bool[ushort.MaxValue + 1]).Bind(present =>
            Enumerable.Sequence(ids.Window.Top, ids.Window.Bottom - 1, rows).IterM(top =>
                ids.Read(Rectangle.Intersect(ids.Window, ids.Window with { Y = top, Height = rows })).Bind(part => IO.lift(() => {
                    ReadOnlyMemory2D<Vector4> view = part.View;
                    ParallelHelper.For2D(..view.Height, ..view.Width, new Marking(view, id => !Volatile.Read(ref present[id]), id => Volatile.Write(ref present[id], true)));
                }))).Map(_ => present));
    }

    private readonly struct Marking(ReadOnlyMemory2D<Vector4> ids, Func<ushort, bool> missing, Action<ushort> mark) : IAction2D {
        public void Invoke(int i, int j) => RenderOwnerId.Decoded(ids.Span[i, j].X).Filter(missing).Iter(mark);
    }
}
