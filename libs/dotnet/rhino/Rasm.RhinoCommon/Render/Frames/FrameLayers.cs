using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Helpers;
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

[Flags]
public enum OverlayFeatures {
    None = 0,
    Points = (int)rasm_rhino_overlay_features_flags.points,
    Lights = (int)rasm_rhino_overlay_features_flags.lights,
    MeshWires = (int)rasm_rhino_overlay_features_flags.mesh_wires,
    Isocurves = (int)rasm_rhino_overlay_features_flags.isocurves,
    Edges = (int)rasm_rhino_overlay_features_flags.edges,
    Text = (int)rasm_rhino_overlay_features_flags.text,
    Curves = (int)rasm_rhino_overlay_features_flags.curves,
    Annotations = (int)rasm_rhino_overlay_features_flags.annotations,
    SubDWires = (int)rasm_rhino_overlay_features_flags.subd_wires,
    SectionFill = (int)rasm_rhino_overlay_features_flags.section_fill,
    SectionBoundary = (int)rasm_rhino_overlay_features_flags.section_boundary,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FrameLayers(RhinoDoc Document, CameraView Camera) {
    private const ushort IdMask = 0x7FFF;

    public required ChannelNaming Naming { get; init; }
    public bool ViewSpace { get; init; }
    public bool Position { get; init; }
    public bool Mattes { get; init; } = true;
    public Option<Rectangle> Region { get; init; }
    public Gamut Working { get; init; } = Gamut.StandardRgb;

    // --- [LAYERS]

    public IO<Seq<ExrLayer<PixelFrame>>> Read(IRenderedFrame frame, Option<Seq<RenderChannel>> channels = default)
        => from held in frame.Channels
           from size in frame.Size
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           let window = Region.IfNone(() => new Rectangle(System.Drawing.Point.Empty, size))
           from cropped in IO.lift(PixelExtent.Validated(window.Width, window.Height))
           let asked = channels.IfNone(() => held.Requested.Map<RenderChannel>(static id => new RenderChannel.Standard(RenderWindow.StandardChannelForGuid(id))))
               .Choose(static channel => channel is RenderChannel.Standard {
                   Channel: RenderWindow.StandardChannels.DistanceFromCamera or RenderWindow.StandardChannels.NormalXYZ or RenderWindow.StandardChannels.AlbedoRGB
                       or RenderWindow.StandardChannels.MaterialIds or RenderWindow.StandardChannels.ObjectIds or RenderWindow.StandardChannels.WireframePointsRGBA
                       or RenderWindow.StandardChannels.WireframeIsocurvesRGBA or RenderWindow.StandardChannels.WireframeCurvesRGBA
                       or RenderWindow.StandardChannels.WireframeAnnotationsRGBA,
               } standard ? Some(standard.Channel) : None)
           let read = (Position ? asked.Add(RenderWindow.StandardChannels.DistanceFromCamera) : asked)
               .Filter(channel => held.Holds(new RenderChannel.Standard(channel))).Distinct().Strict()
           let meters = (float)LengthUnit.Scale(Camera.Unit, in LengthUnit.Meters)
           from frames in read.MapM(channel => frame.Read(channel, Some(window)).Map(pixels => (Channel: channel, Frame: Framed(
               pixels,
               channel is RenderWindow.StandardChannels.AlbedoRGB or RenderWindow.StandardChannels.WireframePointsRGBA or RenderWindow.StandardChannels.WireframeIsocurvesRGBA
                   or RenderWindow.StandardChannels.WireframeCurvesRGBA or RenderWindow.StandardChannels.WireframeAnnotationsRGBA
                   ? Light(Working)
                   : new PixelContent.Values(),
               cropped,
               extent,
               window.Location))))
           from planes in IO.lift(frames.Traverse(row => Planes(row.Channel, row.Frame, meters)).As())
           from placed in IO.lift(Position
               ? frames.Find(static row => row.Channel is RenderWindow.StandardChannels.DistanceFromCamera)
                   .ToFin(Fault.Of(RhinoReason.Missing, RenderWindow.StandardChannels.DistanceFromCamera))
                   .Bind(row => Camera.Imaging.Map(camera => Seq(Naming.Position(GuideRole.Depth.Measured(PixelPass.Of(row.Frame), row.Frame.Size, Some(meters)), camera))))
               : Seq<ExrLayer<PixelPass>>())
           from rendered in (planes.Flatten() + placed).MapM(layer => Rendered(layer, window.Location, cropped, extent))
           select rendered;

    private Fin<Seq<ExrLayer<PixelPass>>> Planes(RenderWindow.StandardChannels channel, PixelFrame frame, float meters)
        => from plane in Fin.Succ(toSeq(GuideRole.Items).Find(role => role.Channel == new RenderChannel.Standard(channel))
               .Map(role => role.Measured(PixelPass.Of(frame), frame.Size, Some(meters)))
               .IfNone(() => PixelPass.Of(frame)))
           from view in ViewSpace && channel is RenderWindow.StandardChannels.NormalXYZ ? Camera.Imaging.Map(static camera => Some(camera)) : Option<Camera>.None
           let named = channel switch {
               RenderWindow.StandardChannels.DistanceFromCamera => Seq(Naming.Depth(plane),
                   new ExrLayer<PixelPass>("InverseDepth", new PixelPass.Positional(plane, new PositionalOperation.Reciprocal()), ExrChannels.Z)),
               RenderWindow.StandardChannels.NormalXYZ => Seq(Naming.Normals("Normal", plane, view)),
               RenderWindow.StandardChannels.AlbedoRGB => Seq(new ExrLayer<PixelPass>("DiffCol", plane, ExrChannels.Rgb)),
               RenderWindow.StandardChannels.MaterialIds => Seq(new ExrLayer<PixelPass>("IndexMA", plane, ExrChannels.V)),
               RenderWindow.StandardChannels.ObjectIds => Seq(new ExrLayer<PixelPass>("IndexOB", plane, ExrChannels.V)),
               var wire => Seq(new ExrLayer<PixelPass>(wire.ToString(), plane, ExrChannels.Rgba)),
           }
           from mattes in Mattes && channel is RenderWindow.StandardChannels.MaterialIds or RenderWindow.StandardChannels.ObjectIds
               ? Matted(channel, plane, Identified(Owners(Document, channel), Present(frame.View)))
               : Seq<ExrLayer<PixelPass>>()
           select named + mattes;

    private static Fin<Seq<ExrLayer<PixelPass>>> Matted(RenderWindow.StandardChannels channel, PixelPass plane, Seq<(ushort Id, Option<string> Name, Vector3 Color)> identities)
        => toSeq(identities.GroupBy(static owner => owner.Name.IfNone(() => owner.Id.ToString(CultureInfo.InvariantCulture)), StringComparer.Ordinal))
            .Map(group => (Name: $"{channel}.{group.Key}", Colors: toMap(group.Select(static owner => (owner.Id, owner.Color)))))
            .Strict() switch {
                { IsEmpty: true } => Seq<ExrLayer<PixelPass>>(),
                var named => (Name: channel.ToString(), Colors: toMap(identities.Map(static owner => (owner.Id, owner.Color)))).Cons(named)
                    .Traverse(matte => Rasm.Imaging.Files.ImageFile.Matte(plane, matte.Colors).Map(pixels => new ExrLayer<PixelPass>(matte.Name, pixels, ExrChannels.Rgba)))
                    .As(),
            };

    private Seq<(ushort Id, Option<string> Name, Vector3 Color)> Identified(Seq<(ushort Id, Guid Owner, Func<(string Name, Color Color)> Shown)> owners, bool[] present)
        => toSeq(owners.AsEnumerable().Where(owner => present[owner.Id])
                .GroupBy(static owner => owner.Id, static owner => owner.Shown())
                .OrderBy(static group => group.Key)
                .Select(static group => (Id: group.Key, Names: group.Select(static shown => shown.Name).Where(static name => name.Length > 0), group.First().Color))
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

    internal static Seq<(ushort Id, Guid Owner, Func<(string Name, Color Color)> Shown)> Owners(RhinoDoc doc, RenderWindow.StandardChannels channel)
        => channel switch {
            RenderWindow.StandardChannels.MaterialIds => toSeq(doc.RenderMaterials).Map(material => (Channeled(material), material.Id, fun(() => Simulated(material)))),
            RenderWindow.StandardChannels.ObjectIds => toSeq(doc.Objects.GetObjectList(ObjectType.AnyObject)).Map(found =>
                (Channeled(found.Id), found.Id, fun(() => (found.Attributes.Name, found.Attributes.DrawColor(doc))))),
            _ => [],
        };

    internal static ushort Channeled(RhinoDoc doc, Guid owner) => Optional(doc.RenderMaterials.Find(owner)).Map(Channeled).IfNone(() => Channeled(owner));

    private static ushort Channeled(RenderMaterial material) => (ushort)(material.RenderHash & IdMask);

    private static ushort Channeled(Guid found) => (ushort)(RhinoMath.CRC32(0u, found.ToByteArray()) & IdMask);

    private static (string Name, Color Color) Simulated(RenderMaterial material) {
        using Material simulated = material.ToMaterial(RenderTexture.TextureGeneration.Skip);
        return (material.Name, simulated.DiffuseColor);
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

public closed record OverlayFormat {
    public sealed record Rgba : OverlayFormat;
    public sealed record Coverage : OverlayFormat;
    public sealed record Over(Memory2D<byte> Image) : OverlayFormat;

    internal int PixelBytes
        => this switch {
            Rgba or Over => 4,
            Coverage => 1,
        };

    internal Option<ReadOnlyMemory2D<byte>> Seed
        => this switch {
            Over { Image: var image } => Some<ReadOnlyMemory2D<byte>>(image),
            Rgba or Coverage => None,
        };

    internal rasm_rhino_overlay_format Native
        => this switch {
            Rgba or Over => rasm_rhino_overlay_format.rgba,
            Coverage => rasm_rhino_overlay_format.coverage,
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FrameOverlay {
    [SupportedOSPlatform("macos")]
    public static unsafe IO<Memory2D<byte>> Draw(RhinoDoc doc, CameraView camera, Guid displayMode, OverlayFeatures features, OverlayFormat format)
        => use(IO.lift(camera.Info))
            .Bind(view => IO.lift(() => RenderChannel.Block(features, new Rectangle(System.Drawing.Point.Empty, camera.Pixels), format.PixelBytes, format.Seed,
                pixels => Drawn(doc, view, displayMode, features, format, pixels), view)))
            .Bracket()
            .OnMainThread;

    private static unsafe rasm_rhino_status Drawn(RhinoDoc doc, ViewInfo view, Guid displayMode, OverlayFeatures features, OverlayFormat format, rasm_rhino_pixels* pixels) {
        rasm_rhino_render_overlay overlay = new() {
            view = RenderFrame.Viewed(view),
            mode = displayMode,
            document = doc.RuntimeSerialNumber,
            features = (rasm_rhino_overlay_features_flags)features,
            format = format.Native,
            combines = format is OverlayFormat.Over,
        };
        return HostNative.rasm_rhino_render_overlay_read(&overlay, pixels);
    }
}
