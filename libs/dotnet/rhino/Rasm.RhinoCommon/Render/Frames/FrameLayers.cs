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

public enum FrameLayerKind {
    Sample,
    InverseDepth,
    Position,
    Matte,
}

[Description("One layer made of a channel of a frame, read a part at a time")]
public sealed record FrameLayer(RenderChannel.Standard Source, FrameLayerKind Kind, ExrLayer<PixelStream> Layer) {
    [Description("Its colors in another encoding. Numbers stay as they are")]
    public PixelStream Converted(ColorEncoding encoding) => Layer.Pixels.Content is PixelContent.Colors ? Layer.Pixels.Converted(encoding) : Layer.Pixels;
}

[Description("Which channels of a frame become layers beside its picture, and how a file names and states them")]
public sealed record FrameLayers {
    [Description("Channels to take, by default those the render asked for, with those effects read and line work")]
    public Option<Seq<RenderChannel>> Channels { get; init; }
    public ChannelNaming Naming { get; init; } = new("rgba", static role => RenderGuide.For(role).Map(static guide => guide.Key).IfNone(role.ToString), "position", "inverse-depth", Matrix4x4.Identity, Matrix4x4.Identity);
    [Description("Normals along the axes of the camera in place of those of the model")]
    public bool ViewSpace { get; init; }
    [Description("Adds where each pixel lies in the model")]
    public bool Position { get; init; }
    [Description("Channels of numbers that also give a mask for each object or material they hold")]
    public Seq<RenderWindow.StandardChannels> Mattes { get; init; } = [RenderWindow.StandardChannels.ObjectIds, RenderWindow.StandardChannels.MaterialIds];
    [Description("Gamut of a frame that states none of its own")]
    public Gamut Working { get; init; } = Gamut.StandardRgb;

    // --- [READING]

    [Description("The layers of the part of a frame its window shows, each as large as that part")]
    public IO<Seq<FrameLayer>> Read(RenderedView view)
        => from source in IO.lift(() => view.Frame.Source)
           from held in source.Channels
           from size in source.Size
           from window in IO.lift(RenderRegion.Within(size, view.Window))
           from read in IO.lift(Requested(held))
           from normals in IO.lift(Registered(view.Frame.View, view.Camera with { Pixels = size }, read))
           from owners in RenderOwnerId.Of(source.Owners, Some(view.Document), Mattes.Filter(matte => read.Exists(channel => channel.Channel == matte)).Strict())
           from layers in read.MapM(channel => Layered(source, view.Document, channel, window, view.Camera with { Pixels = size }, normals, owners.Filter(row => row.Channel == channel.Channel).Strict()))
           select layers.Flatten();

    private Fin<Seq<RenderChannel.Standard>> Requested(FrameChannels frame) {
        static bool Auxiliary(RenderChannel.Standard row) => row.Channel is not (
            RenderWindow.StandardChannels.None or RenderWindow.StandardChannels.Wireframe or RenderWindow.StandardChannels.RGB or RenderWindow.StandardChannels.RGBA);

        return from supported in Fault.Unless(Channels.ForAll(given => given.ForAll(channel => channel is RenderChannel.Standard row && Auxiliary(row))),
                   RhinoReason.Unsupported, Channels)
               let asked = Channels.Match(
                   Some: static given => given.Choose(static channel => channel is RenderChannel.Standard row ? Some(row) : None),
                   None: () => RenderChannel.Standards.Filter(row => Auxiliary(row) && frame.Holds(row))
                       .Filter(row => frame.Requested.Exists(id => id == row.Id) || row.Wireframe || RenderGuide.Items.Any(role => role.Channel == row)))
               let read = (Position ? asked.Add(RenderGuide.Depth.Channel) : asked).Distinct().Strict()
               let missing = read.Filter(row => !frame.Holds(row))
               from available in Fault.Unless(missing.IsEmpty, RhinoReason.Missing, missing)
               select read;
    }

    private Fin<Option<Camera>> Registered(Option<CameraView> frame, CameraView full, Seq<RenderChannel.Standard> channels) {
        bool normals = ViewSpace && channels.Exists(static channel => channel == RenderGuide.Normal.Channel);
        return from matched in Fault.Unless(!(normals || Position) || frame.ForAll(held => held.SameProjection(full.In(held.Unit))), RhinoReason.Mismatched, full)
               from view in normals ? full.Imaging.Map(Some) : Option<Camera>.None
               select view;
    }

    private IO<Seq<FrameLayer>> Layered(IRenderedFrame frame, RhinoDoc doc, RenderChannel.Standard channel, Rectangle window, CameraView full, Option<Camera> normals, Seq<RenderOwnerId> owners) {
        Gamut working = frame.Working.IfNone(Working);
        PixelContent content = channel.Wireframe || channel == RenderGuide.Albedo.Channel ? FrameImaging.Light(working) : new PixelContent.Values();
        Option<RenderGuide> role = toSeq(RenderGuide.Items).Find(guide => guide.Channel == channel);
        float meters = (float)LengthUnit.Scale(full.Unit, in LengthUnit.Meters);
        return from stream in frame.Stream(channel, content)
               let plane = PixelStream.Together(stream.Extent, window, [content], region => stream.Read(region).Map(static part => Seq(part)))[0]
               from identities in owners.IsEmpty
                   ? IO.pure(Seq<(ushort Id, Option<string> Name, Vector3 Color)>())
                   : Present(plane).Bind(present => IO.lift(() => Identified(doc, working, owners, present)).OnMainThread)
               from single in IO.lift(PixelExtent.Validated(1, 1))
               from named in IO.lift(At(new PixelFrame(window.Location, single, plane.Extent, content, static block => block.Clear()), identities))
               from layers in IO.lift(named.Map((row, index) => (Row: row, Index: index)).Traverse(held =>
                   Streamed(plane, working, held.Row.Layer, part => At(part, identities).Map(rows => rows[held.Index].Layer.Pixels)).Map(layer => new FrameLayer(channel, held.Row.Kind, layer))).As())
               select layers.Strict();

        Fin<Seq<(FrameLayerKind Kind, ExrLayer<Picture> Layer)>> At(PixelFrame part, Seq<(ushort Id, Option<string> Name, Vector3 Color)> identities) {
            Picture plane = role.Fold(Picture.Of(part.Rebased()), (input, guide) => guide.Plane.Measured(input, part.Size, Some(meters)));
            ExrLayer<Picture> sample = role.Map(guide => Naming.Guide(guide.Plane, plane, normals))
                .IfNone(() => new ExrLayer<Picture>(channel.Channel.ToString(), plane, channel.Wireframe ? ExrChannels.Rgba : ExrChannels.V));
            bool depth = channel == RenderGuide.Depth.Channel;
            return from position in Conversions.Present(Position && depth, part.Window).Traverse(area => full.Cropped(area).Bind(static view => view.Imaging)).As()
                   from mattes in role.Traverse(guide => Naming.Mattes(guide.Plane, plane, identities)).As()
                   select Seq((FrameLayerKind.Sample, sample))
                       + Conversions.Present(depth, FrameLayerKind.InverseDepth).Map(kind => (kind, Naming.InverseDepth(plane))).ToSeq()
                       + position.Map(camera => (FrameLayerKind.Position, Naming.Position(plane, camera))).ToSeq()
                       + mattes.IfNone([]).Map(static matte => (FrameLayerKind.Matte, matte));
        }
    }

    private static Fin<ExrLayer<PixelStream>> Streamed(PixelStream plane, Gamut working, ExrLayer<Picture> layer, Func<PixelFrame, Fin<Picture>> picture) {
        PixelContent content = layer.Pixels is Picture.Image ? plane.Content : layer.Pixels.Content.Encoded(ColorEncoding.Linear(working));
        PixelStream drawn = layer.Pixels is Picture.Image ? plane : plane with {
            Content = content,
            Read = region => from part in plane.Read(region)
                             from pass in IO.lift(picture(part))
                             from renderer in MetalRenderer.Default
                             from rendered in renderer.Rendered(pass, part.Size)
                             select new PixelFrame(part.Origin, part.Size, part.Extent, content, block => rendered.Block.CopyTo(block)),
        };
        return drawn.Rebased().Map(pixels => layer.Map(_ => pixels));
    }

    // --- [IDENTITIES]

    private static Seq<(ushort Id, Option<string> Name, Vector3 Color)> Identified(RhinoDoc doc, Gamut working, Seq<RenderOwnerId> owners, bool[] present) {
        return toSeq(owners.Filter(owner => present[owner.Id]).Bind(owner => owner.Owners.Map(id => (owner.Id, Shown: Shown(owner.Channel, id))))
                .GroupBy(static owner => owner.Id, static owner => owner.Shown)
                .OrderBy(static group => group.Key)
                .Select(static group => (Id: group.Key, Names: group.SelectMany(static shown => shown.Name.ToSeq())
                    .Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal), group.First().Color))
                .Select(owner => (owner.Id, Name: Conversions.Present(string.Join(", ", owner.Names)),
                    Color: working.Linear(new Unicolour(ColourSpace.Rgb255, owner.Color.R, owner.Color.G, owner.Color.B)).AsVector3())))
            .Strict();

        (Option<string> Name, Color Color) Shown(RenderWindow.StandardChannels channel, Guid owner)
            => (channel is RenderWindow.StandardChannels.ObjectIds
                    ? Optional(doc.Objects.FindId(owner)).Map(item => (SceneMember.Named(item), item.Attributes.DrawColor(doc)))
                    : Optional(doc.RenderMaterials.Find(owner)).Map(Simulated))
                .IfNone(() => (Some(owner.ToString("D", CultureInfo.InvariantCulture)), Color.White));

        static (Option<string> Name, Color Color) Simulated(RenderMaterial material) {
            using Material simulated = material.ToMaterial(RenderTexture.TextureGeneration.Skip);
            return (Conversions.Present(material.Name), simulated.DiffuseColor);
        }
    }

    private static IO<bool[]> Present(PixelStream ids) {
        int rows = int.Max(1, (1 << 24) / ids.Window.Width);
        return IO.lift(static () => new bool[ushort.MaxValue + 1]).Bind(present =>
            Enumerable.Sequence(ids.Window.Top, ids.Window.Bottom - 1, rows).IterM(top =>
                ids.Read(Rectangle.Intersect(ids.Window, ids.Window with { Y = top, Height = rows })).Bind(part => IO.lift(() => {
                    ReadOnlyMemory2D<Vector4> view = part.View;
                    ParallelHelper.For2D(..view.Height, ..view.Width, new Marking(view, id => !Volatile.Read(ref present[id]), id => Volatile.Write(ref present[id], value: true)));
                }))).Map(_ => present));
    }

    private readonly struct Marking(ReadOnlyMemory2D<Vector4> ids, Func<ushort, bool> missing, Action<ushort> mark) : IAction2D {
        public void Invoke(int i, int j) => RenderOwnerId.Decoded(ids.Span[i, j].X).Filter(missing).Iter(mark);
    }
}
