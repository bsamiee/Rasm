using System.Diagnostics.CodeAnalysis;
using System.Drawing;
using System.Numerics;
using System.Runtime.Versioning;
using Metal;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Metal;
using Rasm.Metal.Frames;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StackRun(Option<RhinoDoc> Document, EffectChain Stack) {

    // --- [SETTINGS]

    private static EffectFiles Shared { get; } = EffectFiles.Create(image: Some<Func<string, IO<PixelFrame>>>(static path => ImageDecoding.Read(path)));

    [field: MaybeNull]
    public EffectFiles Files {
        get
            => field ?? Document.Map(static doc => Shared with {
                Resolve = path => IO.lift(Fin<string> () => Utilities.FindFile(doc, path, unpackFromBitmapTableIfNecessary: true) switch {
                    { Length: > 0 } found => found,
                    _ => Fault.Of(RhinoReason.Missing, path),
                }).OnMainThread,
            }).IfNone(Shared);
        init;
    }
    public Option<NodaTime.Duration> Time { get; init; }
    public Option<CameraView> Camera { get; init; }
    public Option<CameraView> PreviousCamera { get; init; }
    public Option<OutputDepth> Depth { get; init; }
    public DisplayDevice Display { get; init; } = DisplayDevice.Srgb;
    public Gamut Working { get; init; } = Gamut.StandardRgb;
    public Option<int> Samples { get; init; }
    public bool Rendering { get; init; }
    public Option<Denoise> SourceDenoise { get; init; }
    public Option<HashMap<Guid, ushort>> OwnerIds { get; init; }
    public Option<PipelinePosition> Position { get; init; }

    public Fin<EffectChain> Planned => Position.Map(position => position.Sliced(Stack)).IfNone(Stack);

    // --- [CONTEXT]

    public IO<EffectContext> Context(PixelExtent extent) => IO.lift(Planned).Bind(chain => Scene(extent, extent, chain.Needs.Guides, None, chain.Needs, None));

    internal IO<EffectGraph> Graph(
        PixelExtent source, PixelExtent size, Seq<GuideRole> held, IO<PixelFrame> subject, EffectNeeds? additional = null,
        Option<Rectangle> window = default, Option<PixelPass> input = default)
        => IO.lift(Planned).Bind(chain => Graph(chain, source, size, held, subject, Optional(additional), window, input));

    private IO<EffectGraph> Graph(EffectChain chain, PixelExtent source, PixelExtent size, Seq<GuideRole> held, IO<PixelFrame> subject,
        Option<EffectNeeds> additional = default, Option<Rectangle> window = default, Option<PixelPass> input = default) {
        EffectNeeds needs = additional.Fold(chain.Needs, static (needs, more) => needs + more);
        return Scene(size, source, held, needs.Subject ? Some(subject) : None, needs, window).Bind(context =>
            chain.Graph(Windowed(input.IfNone(static () => new PixelPass.Frame()), source, size, Sampling.Lanczos, window), context, Files));
    }

    private IO<EffectContext> Scene(
        PixelExtent size, PixelExtent source, Seq<GuideRole> held, Option<IO<PixelFrame>> subject, EffectNeeds needs, Option<Rectangle> window)
        => from view in Camera.Map(static chosen => IO.pure(Some(chosen))).IfNone(() => Document.Traverse(static doc => new CameraSource.Rendered().Read(doc)).As())
           from camera in IO.lift(view.Traverse(chosen => Windowed(chosen, source, size, window).Bind(static windowed => windowed.Imaging)).As())
           from previous in IO.lift(PreviousCamera.Traverse(chosen => Windowed(chosen, source, size, window).Bind(static windowed => windowed.Imaging)).As())
           let meters = view.Map(static chosen => (float)LengthUnit.Scale(chosen.Unit, in LengthUnit.Meters))
           from lights in Document.Traverse(doc => Lit(doc, needs.Lights, view)).As()
           from owners in Owned(needs.Owners)
           from foreground in subject.Traverse(static read => read).As()
           let started = Samples.Fold(new EffectContext(size, Working, Display) {
               Window = window.Map(area => (source, area.Location)),
               Depth = Depth,
               Camera = camera,
               PreviousCamera = previous,
               Lights = lights,
               Owners = owners,
               Subject = foreground.Map(mask => Windowed(PixelPass.Of(mask), mask.Size, size, Sampling.Linear, window.Filter(_ => mask.Size.Equals(source)))),
               Time = Time,
               Rendering = Rendering,
               Guides = toHashMap(needs.Guides.Filter(role => held.Exists(kept => kept == role))
                   .Map(role => (role, Windowed(role.Measured(new PixelPass.Guide(role), source, meters), source, size, Sampled(role), window)))),
           }, static (context, samples) => context with { Samples = samples })
           select Position.Fold(started, static (entered, position) => position.Entered(entered));

    private IO<HashMap<Guid, ushort>> Owned(Seq<Guid> owners)
        => owners.IsEmpty
            ? IO.pure(HashMap<Guid, ushort>())
            : OwnerIds.Match(
                Some: captured => IO.pure(toHashMap(owners.Choose(owner => captured.Find(owner).Map(id => (owner, id))))),
                None: () => IO.lift(() => toHashMap(owners.Choose(owner => Document.Map(doc => (owner, FrameLayers.Channeled(doc, owner)))))).OnMainThread);

    private static Fin<CameraView> Windowed(CameraView camera, PixelExtent source, PixelExtent size, Option<Rectangle> window)
        => window.Match(
            Some: crop => Sized(camera, source).Bind(full => full.Cropped(crop)),
            None: () => Sized(camera, size));

    private static Fin<CameraView> Sized(CameraView camera, PixelExtent extent)
        => camera.Pixels.Width == extent.Width && camera.Pixels.Height == extent.Height ? camera : camera.Sized(new Size(extent.Width, extent.Height));

    private static PixelPass Windowed(PixelPass input, PixelExtent source, PixelExtent size, Sampling sampling, Option<Rectangle> window)
        => window.Match(
            Some: PixelPass (crop) => new PixelPass.Filtered(input, new ImageFilter.Crop(crop)),
            None: () => Scaled(input, source, size, sampling));

    private static IO<SceneLights> Lit(RhinoDoc doc, Seq<Guid> targets, Option<CameraView> camera)
        => use(() => doc.Lights.Sun)
            .Bind(sun => IO.lift(() =>
                from solar in Conversions.Present(sun.Enabled, -sun.Vector).Traverse(static direction => Numeric(direction, 0f)).As()
                let units = doc.ModelUnits
                let meters = LengthUnit.Scale(units, in LengthUnit.Meters)
                let toWorld = new Lazy<Fin<Transform>>(() => camera.ToFin(Fault.Of(RhinoReason.Missing, nameof(CameraView)))
                    .Bind(view => view.In(units).Map(CoordinateSystem.Camera, CoordinateSystem.World)))
                from lights in targets.Traverse(id => Located(
                    doc.Lights.Find(id, ignoreDeleted: true) is >= 0 and var index ? doc.Lights[index] : doc.Objects.FindId(id), meters, toWorld)
                    .Map(found => found.Map(light => (id, light)))).As()
                select new SceneLights(solar, toHashMap(lights.Somes()))))
            .Bracket().OnMainThread;

    private static Fin<Option<Vector4>> Located(RhinoObject? target, double meters, Lazy<Fin<Transform>> toWorld)
        => target switch {
            LightObject { LightGeometry: { IsEnabled: true, LightStyle: not (LightStyle.Ambient or LightStyle.None) } light } =>
                (light.CoordinateSystem is CoordinateSystem.Camera ? toWorld.Value : Transform.Identity)
                .Bind(world => light.IsDirectionalLight
                    ? Numeric(world * -light.Direction, 0f)
                    : Numeric((Vector3d)(world * light.Location * meters), 1f)).Map(Some),
            PointObject { Visible: true, PointGeometry.Location: var location } => Numeric((Vector3d)(location * meters), 1f).Map(Some),
            InstanceObject { Visible: true, InsertionPoint: var location } => Numeric((Vector3d)(location * meters), 1f).Map(Some),
            _ => Option<Vector4>.None,
        };

    private static Fin<Vector4> Numeric(Vector3d vector, float weight)
        => Fault.Unless(vector.IsValid && vector.MaximumCoordinate <= float.MaxValue, RhinoReason.OutOfRange, vector)
            .Map(_ => new Vector4((float)vector.X, (float)vector.Y, (float)vector.Z, weight));

    internal static PixelPass Scaled(PixelPass pass, PixelExtent source, PixelExtent size, Sampling sampling)
        => source.Equals(size) ? pass : new PixelPass.Filtered(pass, new ImageFilter.Scale(size, sampling));

    internal static Sampling Sampled(GuideRole role)
        => role.Map(depth: Sampling.Nearest, normal: Sampling.Linear, albedo: Sampling.Linear, objectId: Sampling.Nearest, materialId: Sampling.Nearest);

    // --- [PASSES]

    [SupportedOSPlatform("macos")]
    public IO<Option<IMTLCommandBuffer>> Encoded(EffectFrame<IMTLTexture> frame)
        => (this with {
            Position = Some(frame.Position),
            Camera = frame.Camera || Camera,
            PreviousCamera = frame.PreviousCamera || PreviousCamera,
            Time = frame.Time || Time,
            Rendering = frame.Rendering,
        }).Placed(frame);

    [SupportedOSPlatform("macos")]
    private IO<Option<IMTLCommandBuffer>> Placed(EffectFrame<IMTLTexture> frame)
        => IO.lift(Planned).Bind(chain => chain.Effects.Exists(static effect => effect.Runs)
            || chain.Unread.Exists(static effect => effect.On && effect.Mix is not 0f)
                ? Pictured(frame, chain)
                : IO.pure(Option<IMTLCommandBuffer>.None));

    [SupportedOSPlatform("macos")]
    private IO<Option<IMTLCommandBuffer>> Pictured(EffectFrame<IMTLTexture> frame, EffectChain chain)
        => from extent in IO.lift(PixelExtent.Validated(frame.Extent.Width, frame.Extent.Height))
           let held = chain.Needs.Guides.Filter(role => frame.Guides.ContainsKey(role.Channel.Id)).Strict()
           from graph in Graph(chain, extent, extent, held, ForegroundMask.Read(frame.Read))
           from buffer in graph.Steps.IsEmpty ? IO.pure(Option<IMTLCommandBuffer>.None) : Pictured(frame, graph, held)
           select buffer;

    [SupportedOSPlatform("macos")]
    private IO<Option<IMTLCommandBuffer>> Pictured(EffectFrame<IMTLTexture> frame, EffectGraph graph, Seq<GuideRole> held)
        => from encoder in PassEncoder.For(frame.Write.Device)
           from buffer in encoder.Encode(
               Position.Map(position => position.Left(graph)).IfNone(graph.Root),
               new FrameTextures(frame.Read, frame.Write, held.ToFrozenDictionary(static role => role, role => frame.Guides[role.Channel.Id])),
               Some<IProgress<double>>(new Reporting(frame.Report)))
           select Some<IMTLCommandBuffer>(buffer);

    public IO<PixelFrame> Rendered(IRenderedFrame frame, Option<PixelExtent> size = default)
        => Prepared(frame, size).Bind(static prepared => PassEncoder.Rendered(prepared.Graph.Root, prepared.Pixels));

    public IO<(EffectGraph Graph, FramePixels Pixels)> Prepared(IRenderedFrame frame, Option<PixelExtent> size = default)
        => frame is GradedFrame kept ? kept.Prepared(this, size) :
           from pixels in frame.Size
           from extent in IO.lift(PixelExtent.Validated(pixels.Width, pixels.Height))
           let target = size.Map(extent.Fitted).IfNone(extent)
           from channels in frame.Channels
           from chain in IO.lift(Planned)
           from light in frame.Read(RenderWindow.StandardChannels.RGBA).Map(read => FrameLayers.Framed(read, FrameLayers.Light(Working), extent, extent))
           let held = chain.Needs.Guides.Filter(role => channels.Holds(role.Channel)).Strict()
           from guides in held.MapM(role => frame.Read(role.Channel.Channel).Map(read => (role, FrameLayers.Framed(read, new PixelContent.Values(), extent, extent))))
           from graph in Graph(chain, extent, target, held, ForegroundMask.Read(light))
           select (graph, new FramePixels(target) { Frame = light, Guides = toHashMap(guides) });
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class Reporting(Func<double, IO<Unit>> report) : IProgress<double> {
    public void Report(double value) => ignore(report(value).RunSafe());
}
