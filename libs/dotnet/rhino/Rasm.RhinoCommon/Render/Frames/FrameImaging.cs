using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class RenderGuide {
    public static readonly RenderGuide Depth = new(nameof(Depth), PlaneRole.Depth, RenderWindow.StandardChannels.DistanceFromCamera);
    public static readonly RenderGuide Normal = new(nameof(Normal), PlaneRole.Normal, RenderWindow.StandardChannels.NormalXYZ);
    public static readonly RenderGuide Albedo = new(nameof(Albedo), PlaneRole.Albedo, RenderWindow.StandardChannels.AlbedoRGB);
    public static readonly RenderGuide ObjectId = new(nameof(ObjectId), PlaneRole.ObjectId, RenderWindow.StandardChannels.ObjectIds);
    public static readonly RenderGuide MaterialId = new(nameof(MaterialId), PlaneRole.MaterialId, RenderWindow.StandardChannels.MaterialIds);

    public PlaneRole Plane { get; }
    public RenderChannel.Standard Channel { get; }

    private RenderGuide(string name, PlaneRole plane, RenderWindow.StandardChannels channel)
        : this(JsonNamingPolicy.KebabCaseLower.ConvertName(name), plane, new RenderChannel.Standard(channel)) { }

    public static Option<RenderGuide> For(PlaneRole plane) => toSeq(Items).Find(guide => guide.Plane == plane);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FrameImaging {
    public static PixelContent Light(Gamut working) => new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.Linear(working));

    // --- [FRAMES]

    extension(IRenderedFrame frame) {
        [Description("Gamut the light was saved or captured in, none for one Rhino still holds")]
        public Option<Gamut> Working => frame.Source switch { FrameSource source => source.Working, FrameArchive archive => archive.Working, _ => None };

        [Description("Part of a channel, placed where it lies in the whole picture")]
        public IO<PixelFrame> Plane(RenderChannel.Standard channel, PixelContent content, Option<Rectangle> region = default)
            => from size in frame.Size
               from area in IO.lift(RenderRegion.Within(size, region))
               from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
               from part in IO.lift(PixelExtent.Validated(area.Width, area.Height))
               from read in frame switch {
                   FrameSource source => IO.lift(source.Plane(channel.Channel).Map(plane => area == plane.Window ? plane.As(content)
                       : new PixelFrame(area.Location, part, extent, content, pixels => plane.View.Span.Slice(area.Y, area.X, area.Height, area.Width)
                           .CopyTo(MemoryMarshal.Cast<float, Vector4>(pixels))))),
                   FrameArchive archive => archive.Plane(channel, area).Map(plane => plane.As(content)),
                   RenderFrame live => live.Read(channel.Channel, area, fill => new PixelFrame(area.Location, part, extent, content, fill)),
                   _ => from pixels in frame.Read(channel.Channel, area)
                        from aligned in guard<Error>(pixels.Height == area.Height && pixels.Width == 4 * area.Width,
                            () => Fault.Of(RhinoReason.Mismatched, (channel, area, pixels.Width, pixels.Height)))
                        select new PixelFrame(area.Location, part, extent, content, block => pixels.Span.CopyTo(block)),
               }
               select read;

        internal IO<Memory2D<float>> Samples(RenderWindow.StandardChannels channel, Option<Rectangle> region)
            => frame.Plane(new RenderChannel.Standard(channel), new PixelContent.Values(), region)
                .Map(static plane => new Memory2D<float>(plane.Block.ToArray(), plane.Size.Height, 4 * plane.Size.Width));

        [Description("A channel read a part at a time")]
        public IO<PixelStream> Stream(RenderChannel.Standard channel, PixelContent content)
            => from size in frame.Size
               from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
               select PixelStream.Declared(extent, content) with { Read = region => frame.Plane(channel, content, region) };
    }

    // --- [VIEWS]

    extension(PixelView view) {
        [SupportedOSPlatform("macos")]
        public Fin<TextureLease> Upload(TexturePool textures)
            => textures.Leased(new TextureShape(PixelExtent.Validated(view.Size.Width, view.Size.Height).ThrowIfFail(), view.Format.Map(
                rgba32f: MTLPixelFormat.RGBA32Float, rgba16f: MTLPixelFormat.RGBA16Float,
                rgba8: MTLPixelFormat.RGBA8Unorm, bgra8: MTLPixelFormat.BGRA8Unorm), MTLTextureUsage.ShaderRead),
                view.Bytes.AsSpan2D(0, view.Size.Height, view.Size.Width * view.Format.Bytes, view.Stride - view.Size.Width * view.Format.Bytes), view.BottomUp);
    }

    extension(CameraView view) {
        public Fin<Camera> Imaging {
            get {
                CameraView metric = view.In(LengthUnit.Meters);
                Rectangle3d sheet = metric.SheetAt(1d);
                Vector2 center = new((float)sheet.X.Mid, (float)sheet.Y.Mid);
                Vector2 size = new((float)sheet.X.Length, (float)sheet.Y.Length);
                return from toWorld in metric.Map(CoordinateSystem.Camera, CoordinateSystem.World)
                       from extent in PixelExtent.Validated(metric.Pixels.Width, metric.Pixels.Height)
                       let signs = Vector2.CopySign(Vector2.One, size)
                       from window in ViewWindow.Validated(center * signs, size * signs)
                       let lens = metric.Pose.Lens is CameraLens.Parallel ? (Rasm.Imaging.Cameras.Projection)new Rasm.Imaging.Cameras.Projection.Orthographic(extent, window) : new Rasm.Imaging.Cameras.Projection.Rectilinear(extent, window)
                       from focus in metric.Blur.Filter(static blur => blur.Mode is ViewInfoFocalBlurModes.Manual)
                           .Traverse(blur => metric.Pose.Lens.Focal(metric.Window.Aspect)
                               .Bind(focal => focal.Traverse(length => new LensFocus { FocalLength = length, Distance = UnitsNet.Length.FromMeters(blur.Distance), FNumber = (float)blur.Aperture }.On(lens).Focusing).As()))
                           .As().Map(static found => found.Bind(static value => value))
                       let basis = MemoryMarshal.Cast<float, Matrix4x4>(toWorld.ToFloatArray(rowDominant: false))[0]
                       select new Camera(Matrix4x4.CreateScale(signs.X, signs.Y, 1f) * basis, lens, focus);
            }
        }
    }

    extension(ViewTile tile) {
        [Description("Light of the tile where it lies in the whole picture, with the samples a renderer took")]
        [SupportedOSPlatform("macos")]
        public IO<(PixelFrame Frame, Option<int> Samples)> Frame(Gamut gamut)
            => from size in IO.lift(PixelExtent.Validated(tile.Area.Width, tile.Area.Height))
               from extent in IO.lift(PixelExtent.Validated(tile.FrameSize.Width, tile.FrameSize.Height))
               from read in tile.Light(static (light, samples) => (Light: light.ToArray(), Samples: samples))
               select (new PixelFrame(tile.Area.Location, size, extent, Light(gamut),
                   block => read.Light.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block))), read.Samples);
    }

    // --- [EFFECTS]

    extension(EffectChain stack) {
        public Seq<RenderGuide> Guides => stack.Needs.RequestedGuides.Choose(RenderGuide.For).Strict();
        public Seq<RenderChannel> Channels => stack.Guides.Map<RenderChannel>(static guide => guide.Channel);
        internal bool Runs => stack.Effects.Exists(static effect => effect.Runs) || stack.Unread.Exists(static effect => effect.Runs);
    }

    extension(PipelinePosition position) {
        internal bool Forms => position.Stage is not PostEffectType.Early || position.ToneMapper == Some(PostEffectUuids.ToneMapper_Clamp);

        internal Fin<EffectChain> Sliced(EffectChain stack) {
            EffectStage from = position.Stage is PostEffectType.Late ? EffectStage.Display : EffectStage.SceneLight;
            EffectStage through = position.Forms ? EffectStage.Display : EffectStage.SceneLight;
            Seq<Effect> held = stack.Effects.Filter(effect => effect.Kind.Stage >= from && effect.Kind.Stage <= through).Strict();
            return held.Count == stack.Effects.Count ? stack : EffectChain.Validated(held, stack.Unread);
        }

        internal Fin<EffectContext> Entered(EffectContext context)
            => Signal(position.Applied).Map(applied => applied.Match(
                Some: signal => context with { Signal = signal, DisplayReferred = true },
                None: () => context with { DisplayReferred = position.Stage is PostEffectType.Late }));

        internal Fin<Picture> Left(EffectGraph graph)
            => (Signal(position.Applied), Signal(position.Pending)).Apply((applied, pending) => applied.Match(
                Some: signal => graph.Root.Converted(graph.Context.Encoding, graph.Context.Encoding with { Transfer = signal }),
                None: () => pending.Filter(_ => graph.Context.Signal is not Transfer.Linear)
                    .Fold(graph.Root, static Picture (root, gamma) => new Picture.Point(root, gamma.Decode)))).As();
    }

    private static Fin<Option<Transfer.Gamma>> Signal(Option<float> gamma) => gamma.Traverse(static exponent => Transfer.Gamma.Of(exponent)).As();
}
