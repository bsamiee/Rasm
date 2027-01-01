using System.Drawing;
using System.Globalization;
using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Metal;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

public enum FrameLayerKind {
    Sample,
    InverseDepth,
    Position,
    Matte,
}

public sealed record FrameLayer(RenderChannel.Standard Source, FrameLayerKind Kind, ExrLayer<PixelReader> Layer) {
    public PixelReader Converted(ColorEncoding encoding) => Layer.Pixels.Content is PixelContent.Colors ? Layer.Pixels.Converted(encoding) : Layer.Pixels;
}

public sealed record FrameLayers {
    public Option<Seq<RenderChannel>> Channels { get; init; }
    public ChannelNaming Naming { get; init; } = new("rgba", static role => RenderGuide.For(role).Map(static guide => guide.Key).IfNone(role.ToString), "position", "inverse-depth", Matrix4x4.Identity, Matrix4x4.Identity);
    public bool ViewSpace { get; init; }
    public bool Position { get; init; }
    public Seq<RenderWindow.StandardChannels> Mattes { get; init; } = [RenderWindow.StandardChannels.ObjectIds, RenderWindow.StandardChannels.MaterialIds];
    public Gamut Working { get; init; } = Gamut.StandardRgb;

    // --- [READING]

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
        return Fault.Unless(!(normals || Position) || frame.ForAll(held => held.SameProjection(full.In(held.Unit))), RhinoReason.Mismatched, full)
            .Bind(_ => normals ? full.Imaging.Map(Some) : Option<Camera>.None);
    }

    private IO<Seq<FrameLayer>> Layered(IRenderedFrame frame, RhinoDoc doc, RenderChannel.Standard channel, Rectangle window, CameraView full, Option<Camera> normals, Seq<RenderOwnerId> owners) {
        Gamut working = frame.Working.IfNone(Working);
        PixelContent content = channel.Wireframe || channel == RenderGuide.Albedo.Channel ? FrameImaging.Light(working) : new PixelContent.Values();
        Option<PlaneRole> role = toSeq(RenderGuide.Items).Find(guide => guide.Channel == channel).Map(static guide => guide.Plane);
        float meters = (float)LengthUnit.Scale(full.Unit, in LengthUnit.Meters);
        bool depth = channel == RenderGuide.Depth.Channel;
        return from stream in frame.Stream(channel, content)
               let plane = PixelReader.Together(stream.Extent, window, [content], region => stream.Read(region).Map(static part => Seq(part)))[0]
               from identities in owners.IsEmpty
                   ? IO.pure(Seq<(ushort Id, Option<string> Name, Vector3 Color)>())
                   : Present(plane).Bind(present => Identified(doc, working, owners, present).OnMainThread)
               from position in IO.lift(Conversions.Present(Position && depth, window).Traverse(CameraAt).As())
               let input = new Picture.Frame()
               let sample = Sample(role.Fold<Picture>(input, (source, guide) => guide.Measured(source, stream.Extent, Some(meters))))
               let mattes = role.ToSeq().Bind(guide => Naming.Mattes(guide, identities))
               from layers in IO.lift((Seq(Streamed(plane, FrameLayerKind.Sample, sample, part => Sample(Measured(part)).Pixels))
                   + Conversions.Present(depth, FrameLayerKind.InverseDepth).Map(kind => Streamed(plane, kind, Naming.InverseDepth(input),
                       part => Naming.InverseDepth(Measured(part)).Pixels)).ToSeq()
                   + position.Map(camera => Streamed(plane, FrameLayerKind.Position, Naming.Position(input, camera),
                       part => CameraAt(part.Window).Map(view => Naming.Position(Measured(part), view).Pixels))).ToSeq()
                   + mattes.Map(matte => Streamed(plane, FrameLayerKind.Matte, matte, part => PositionalOperation.Matte.Of(Measured(part), matte.Pixels))))
                   .Traverse(identity).As())
               select layers.Strict();

        Fin<Camera> CameraAt(Rectangle area) => full.Cropped(area).Bind(static view => view.Imaging);
        Picture Measured(PixelFrame part) => role.Fold(Picture.Of(part.Rebased()), (input, guide) => guide.Measured(input, part.Size, Some(meters)));

        ExrLayer<Picture> Sample(Picture input) => role.Map(guide => Naming.Guide(guide, input, normals))
            .IfNone(() => new ExrLayer<Picture>(channel.Channel.ToString(), input, channel.Wireframe ? ExrChannels.Rgba : ExrChannels.V));

        Fin<FrameLayer> Streamed<T>(PixelReader plane, FrameLayerKind kind, ExrLayer<T> layer, Func<PixelFrame, Fin<Picture>> picture) where T : notnull {
            PixelContent output = layer.Pixels is Picture pass ? pass.Content.Encoded(ColorEncoding.Linear(working)) : new PixelContent.Values();
            PixelReader drawn = layer.Pixels is Picture.Frame ? plane : plane with {
                Content = output,
                Read = region => (from part in plane.Read(region)
                                  from image in IO.lift(picture(part))
                                  from renderer in Scopes.Acquired(MetalRenderer.Default)
                                  from rendered in renderer.Rendered(image, part.Size)
                                  select new PixelFrame(part.Origin, part.Extent, output, rendered.View.Span)).Bracket(),
            };
            return drawn.Rebased().Map(pixels => new FrameLayer(channel, kind, layer.Map(_ => pixels)));
        }
    }

    // --- [IDENTITIES]

    private static IO<Seq<(ushort Id, Option<string> Name, Vector3 Color)>> Identified(RhinoDoc doc, Gamut working, Seq<RenderOwnerId> owners, bool[] present) {
        return owners.Filter(owner => present[owner.Id]).Bind(owner => owner.Owners.Map(id => (owner.Id, owner.Channel, Owner: id)))
            .MapM(row => Shown(row.Channel, row.Owner).Map(shown => (row.Id, Shown: shown)))
            .Map(rows => toSeq(rows.GroupBy(static owner => owner.Id, static owner => owner.Shown)
                .OrderBy(static group => group.Key)
                .Select(static group => (Id: group.Key, Names: group.SelectMany(static shown => shown.Name.ToSeq())
                    .Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal), group.First().Color))
                .Select(owner => (owner.Id, Name: Conversions.Present(string.Join(", ", owner.Names)),
                    Color: working.Linear(new Unicolour(ColourSpace.Rgb255, owner.Color.R, owner.Color.G, owner.Color.B)).AsVector3())))
                .Strict());

        IO<(Option<string> Name, Color Color)> Shown(RenderWindow.StandardChannels channel, Guid owner)
            => (channel is RenderWindow.StandardChannels.ObjectIds
                    ? Optional(doc.Objects.FindId(owner)).Map(item => IO.pure((SceneMember.Named(item), item.Attributes.DrawColor(doc))))
                    : Optional(doc.RenderMaterials.Find(owner)).Map(material => MaterialSampling.Simulated(material,
                        simulated => (Conversions.Present(material.Name), simulated.DiffuseColor))))
                .IfNone(() => IO.pure((Some(owner.ToString("D", CultureInfo.InvariantCulture)), Color.White)));
    }

    private static IO<bool[]> Present(PixelReader ids)
        => from pixels in IO.lift(ids.Rebased())
           let present = new bool[ushort.MaxValue + 1]
           from marked in pixels.ReadRows(AlphaConvention.Opaque, (_, rows) => {
               foreach (Vector4 pixel in rows)
                   if (RenderOwnerId.Decoded(pixel.X).ToNullable() is { } id) present[id] = true;
           })
           select present;
}
