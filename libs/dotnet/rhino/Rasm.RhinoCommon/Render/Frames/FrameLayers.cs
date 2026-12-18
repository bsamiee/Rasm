using System.Drawing;
using System.Globalization;
using System.Numerics;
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

public sealed record FrameLayers(RhinoDoc Document, CameraView Camera) {
    private const ushort IdMask = 0x7FFF;

    public required ChannelNaming Naming { get; init; }
    public bool ViewSpace { get; init; }
    public bool Position { get; init; }
    public Seq<RenderWindow.StandardChannels> Mattes { get; init; } = [RenderWindow.StandardChannels.ObjectIds, RenderWindow.StandardChannels.MaterialIds];
    public Option<Rectangle> Region { get; init; }
    public Gamut Working { get; init; } = Gamut.StandardRgb;

    // --- [LAYERS]

    public IO<Seq<(RenderWindow.StandardChannels Channel, Seq<ExrLayer<PixelFrame>> Planes, Seq<ExrLayer<PixelFrame>> Mattes)>> Read(
        IRenderedFrame frame, Option<Seq<RenderChannel>> channels = default)
        => from held in frame.Channels
           from size in frame.Size
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           let window = Region.IfNone(() => new Rectangle(System.Drawing.Point.Empty, size))
           from valid in IO.lift(Fault.Unless(RenderRegion.Fits(window, size), RhinoReason.OutOfRange, (window, size)))
           from cropped in IO.lift(PixelExtent.Validated(window.Width, window.Height))
           from registration in IO.lift(Position ? (Camera.Pixels == size ? Fin.Succ(Camera) : Camera.Sized(size)).Bind(camera => camera.Cropped(window))
               .Bind(static camera => camera.Imaging).Map(Some) : Fin.Succ(Option<Camera>.None))
           let asked = channels.IfNone(() => held.Requested.Map<RenderChannel>(static id => new RenderChannel.Standard(RenderWindow.StandardChannelForGuid(id))))
               .Choose(static channel => channel is RenderChannel.Standard { Channel: var standard } && standard is not (
                       RenderWindow.StandardChannels.None or RenderWindow.StandardChannels.Wireframe or RenderWindow.StandardChannels.RGB or RenderWindow.StandardChannels.RGBA)
                   ? Some(standard)
                   : None)
           let read = (Position ? asked.Add(RenderWindow.StandardChannels.DistanceFromCamera) : asked)
               .Filter(channel => held.Holds(new RenderChannel.Standard(channel))).Distinct().Strict()
           from ready in IO.lift(Fault.Unless(!Position || read.Exists(static channel => channel is RenderWindow.StandardChannels.DistanceFromCamera),
               RhinoReason.Missing, RenderWindow.StandardChannels.DistanceFromCamera))
           let meters = (float)LengthUnit.Scale(Camera.Unit, in LengthUnit.Meters)
           from frames in read.MapM(channel => frame.Read(channel, Some(window)).Map(pixels => (Channel: channel, Frame: Framed(
               pixels,
               channel is RenderWindow.StandardChannels.AlbedoRGB || new RenderChannel.Standard(channel).Wireframe
                   ? Light(Working)
                   : new PixelContent.Values(),
               cropped,
               extent,
               window.Location))))
           from planes in IO.lift(() => {
               Option<GradedFrame> captured = frame is GradedFrame graded ? Some(graded) : None;
               Seq<RhinoObject> objects = captured.IsNone && read.Exists(channel => Mattes.Contains(channel)) ? Objects(Document) : [];
               return frames.Traverse(row => {
                   Seq<(ushort Id, Guid Owner, Func<(Option<string> Name, Color Color)> Shown)> owners = Mattes.Contains(row.Channel)
                       ? captured.Map(kept => Captured(kept, row.Channel)).IfNone(() => Owners(Document, objects, row.Channel))
                       : [];
                   return Planes(row.Channel, row.Frame, meters, owners, registration).Map(layers => (row.Channel, layers.Planes, layers.Mattes));
               }).As();
           }).OnMainThread
           from rendered in planes.MapM(row =>
               from samples in row.Planes.MapM(layer => Rendered(layer, window.Location, cropped, extent))
               from mattes in row.Mattes.MapM(layer => Rendered(layer, window.Location, cropped, extent))
               select (row.Channel, Planes: samples, Mattes: mattes))
           select rendered;

    private Fin<(Seq<ExrLayer<PixelPass>> Planes, Seq<ExrLayer<PixelPass>> Mattes)> Planes(
        RenderWindow.StandardChannels channel, PixelFrame frame, float meters,
        Seq<(ushort Id, Guid Owner, Func<(Option<string> Name, Color Color)> Shown)> owners, Option<Camera> registration)
        => from view in ViewSpace && channel is RenderWindow.StandardChannels.NormalXYZ ? Camera.Imaging.Map(static camera => Some(camera)) : Option<Camera>.None
           let plane = toSeq(GuideRole.Items).Find(role => role.Channel == new RenderChannel.Standard(channel))
               .Map(role => role.Measured(PixelPass.Of(frame), frame.Size, Some(meters)))
               .IfNone(() => PixelPass.Of(frame))
           let named = channel switch {
               RenderWindow.StandardChannels.DistanceFromCamera => Seq(Naming.Depth(plane),
                   new ExrLayer<PixelPass>("InverseDepth", new PixelPass.Positional(plane, new PositionalOperation.Reciprocal()), ExrChannels.Z)),
               RenderWindow.StandardChannels.NormalXYZ => Seq(Naming.Normals("Normal", plane, view)),
               RenderWindow.StandardChannels.AlbedoRGB => Seq(new ExrLayer<PixelPass>("DiffCol", plane, ExrChannels.Rgb)),
               RenderWindow.StandardChannels.MaterialIds => Seq(new ExrLayer<PixelPass>("IndexMA", plane, ExrChannels.V)),
               RenderWindow.StandardChannels.ObjectIds => Seq(new ExrLayer<PixelPass>("IndexOB", plane, ExrChannels.V)),
               var auxiliary => Seq(new ExrLayer<PixelPass>(auxiliary.ToString(), plane,
                   new RenderChannel.Standard(auxiliary).Wireframe ? ExrChannels.Rgba : ExrChannels.V)),
           }
           let position = registration.Filter(_ => channel is RenderWindow.StandardChannels.DistanceFromCamera).Map(camera => Naming.Position(plane, camera)).ToSeq()
           from mattes in !owners.IsEmpty
               ? Matted(channel, plane, Identified(owners, Present(frame.View)))
               : Seq<ExrLayer<PixelPass>>()
           select (named + position, mattes);

    private Seq<(ushort Id, Guid Owner, Func<(Option<string> Name, Color Color)> Shown)> Captured(GradedFrame frame, RenderWindow.StandardChannels channel)
        => frame.CapturedOwnerIds.Filter(owner => owner.Channel == channel).Bind(owner => owner.Owners
            .Map(id => (owner.Id, id, fun(() => channel == RenderWindow.StandardChannels.ObjectIds
                ? Optional(Document.Objects.FindId(id)).Map(item => (Name(item), item.Attributes.DrawColor(Document)))
                    .IfNone(() => (Some(id.ToString("D", CultureInfo.InvariantCulture)), Color.White))
                : Optional(Document.RenderMaterials.Find(id)).Map(Simulated)
                    .IfNone(() => (Some(id.ToString("D", CultureInfo.InvariantCulture)), Color.White))))));

    private static Fin<Seq<ExrLayer<PixelPass>>> Matted(RenderWindow.StandardChannels channel, PixelPass plane, Seq<(ushort Id, Option<string> Name, Vector3 Color)> identities)
        => toSeq(identities.GroupBy(static owner => owner.Name.IfNone(() => owner.Id.ToString(CultureInfo.InvariantCulture)), StringComparer.Ordinal))
            .Map(group => (Name: $"{channel}.{group.Key}", Colors: toMap(group.Select(static owner => (owner.Id, owner.Color)))))
            .Strict() switch {
                { IsEmpty: true } => Seq<ExrLayer<PixelPass>>(),
                var named => (Name: channel.ToString(), Colors: toMap(identities.Map(static owner => (owner.Id, owner.Color)))).Cons(named)
                    .Traverse(matte => PositionalOperation.Matte.Of(plane, matte.Colors).Map(pixels => new ExrLayer<PixelPass>(matte.Name, pixels, ExrChannels.Rgba)))
                    .As(),
            };

    private Seq<(ushort Id, Option<string> Name, Vector3 Color)> Identified(Seq<(ushort Id, Guid Owner, Func<(Option<string> Name, Color Color)> Shown)> owners, bool[] present)
        => toSeq(owners.AsEnumerable().Where(owner => present[owner.Id])
                .GroupBy(static owner => owner.Id, static owner => owner.Shown())
                .OrderBy(static group => group.Key)
                .Select(static group => (Id: group.Key, Names: group.SelectMany(static shown => shown.Name.ToSeq()), group.First().Color))
                .Select(owner => (owner.Id, Name: Conversions.Present(string.Join(", ", owner.Names)),
                    Color: Working.Linear(new Unicolour(ColourSpace.Rgb255, owner.Color.R, owner.Color.G, owner.Color.B)).AsVector3())))
            .Strict();

    private static IO<ExrLayer<PixelFrame>> Rendered(ExrLayer<PixelPass> layer, System.Drawing.Point origin, PixelExtent size, PixelExtent extent)
        => (layer.Pixels is PixelPass.Image { Source: ImageSource.Frame held }
                ? IO.pure(held.Data)
                : PassEncoder.Rendered(layer.Pixels, size).Map(rendered => new PixelFrame(origin, size, extent, rendered.Content, block => rendered.Block.CopyTo(block))))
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

    internal static Seq<(ushort Id, Guid Owner, Func<(Option<string> Name, Color Color)> Shown)> Owners(
        RhinoDoc doc, Seq<RhinoObject> objects, RenderWindow.StandardChannels channel)
        => channel switch {
            RenderWindow.StandardChannels.MaterialIds => toSeq((Conversions.Rows(doc.RenderMaterials)
                + Conversions.Rows(doc.Layers).Filter(static layer => !layer.IsDeleted).Choose(static layer => Optional(layer.RenderMaterial))
                + Members(objects).Bind(static row => Materials(row.Item))).DistinctBy(static material => material.Id))
                .Map(static material => (Channeled(material), material.Id, fun(() => Simulated(material)))),
            RenderWindow.StandardChannels.ObjectIds => objects.Map(found =>
                (Channeled(found.Id), found.Id, fun(() => (Name(found), found.Attributes.DrawColor(doc))))),
            _ => [],
        };

    internal static ushort Channeled(RhinoDoc doc, Guid owner) => Optional(doc.RenderMaterials.Find(owner)).Map(Channeled).IfNone(() => Channeled(owner));

    private static ushort Channeled(RenderMaterial material) => (ushort)(material.RenderHash & IdMask);

    private static ushort Channeled(Guid found) => (ushort)(RhinoMath.CRC32(0u, found.ToByteArray()) & IdMask);

    private static (Option<string> Name, Color Color) Simulated(RenderMaterial material) {
        using Material simulated = material.ToMaterial(RenderTexture.TextureGeneration.Skip);
        return (Conversions.Present(material.Name), simulated.DiffuseColor);
    }

    private static bool[] Present(ReadOnlyMemory2D<Vector4> ids) {
        bool[] present = new bool[ushort.MaxValue + 1];
        ParallelHelper.For2D(..ids.Height, ..ids.Width, new Marking(ids, present));
        return present;
    }

    private readonly struct Marking(ReadOnlyMemory2D<Vector4> ids, bool[] present) : IAction2D {
        public void Invoke(int i, int j) => present[ushort.CreateSaturating(ids.Span[i, j].X)] = true;
    }
}
