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
using Rasm.RhinoCommon.Documents.Objects;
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

    // --- [CONTEXT]

    public IO<EffectContext> Context(PixelExtent extent) => Scene(extent, extent, Stack.Needs.Guides, None, Stack.Needs, None);

    internal IO<EffectGraph> Graph(
        PixelExtent source, PixelExtent size, Seq<GuideRole> held, IO<PixelFrame> subject, EffectNeeds? additional = null,
        Option<Rectangle> window = default, Option<PixelPass> input = default) {
        EffectNeeds needs = additional is null ? Stack.Needs : Stack.Needs + additional;
        return Scene(size, source, held, needs.Subject ? Some(subject) : None, needs, window)
            .Bind(context => Stack.Graph(Windowed(input.IfNone(static () => new PixelPass.Frame()), source, size, Sampling.Lanczos, window), context, Files));
    }

    private IO<EffectContext> Scene(
        PixelExtent size, PixelExtent source, Seq<GuideRole> held, Option<IO<PixelFrame>> subject, EffectNeeds needs, Option<Rectangle> window)
        => from view in Camera.Map(static chosen => IO.pure(Some(chosen))).IfNone(() => Document.Traverse(static doc => new CameraSource.Rendered().Read(doc)).As())
           from camera in IO.lift(view.Traverse(chosen => Windowed(chosen, source, size, window).Bind(static windowed => windowed.Imaging)).As())
           from previous in IO.lift(PreviousCamera.Traverse(chosen => Windowed(chosen, source, size, window).Bind(static windowed => windowed.Imaging)).As())
           let meters = view.Map(static chosen => (float)LengthUnit.Scale(chosen.Unit, in LengthUnit.Meters))
           from lights in Document.Traverse(doc => Lit(doc, needs.Lights, view)).As()
           from owners in IO.lift(() => toHashMap(needs.Owners.Choose(owner => OwnerIds.Match(
               Some: captured => captured.Find(owner),
               None: () => Document.Map(doc => FrameLayers.Channeled(doc, owner))).Map(id => (owner, id))))).OnMainThread
           from foreground in subject.Traverse(static read => read).As()
           select Samples.Fold(new EffectContext(size, Working, Display) {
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
           }, static (context, samples) => context with { Samples = samples });

    private static Fin<CameraView> Windowed(CameraView camera, PixelExtent source, PixelExtent size, Option<Rectangle> window)
        => window.Match(
            Some: crop => (camera with { Pixels = new Size(source.Width, source.Height) }).Cropped(crop),
            None: () => camera.Sized(new Size(size.Width, size.Height)));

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
                (light.CoordinateSystem is CoordinateSystem.Camera ? toWorld.Value : Fin.Succ(Transform.Identity))
                .Bind(world => light.IsDirectionalLight
                    ? Numeric(world * -light.Direction, 0f)
                    : Numeric((Vector3d)((world * light.Location) * meters), 1f)).Map(Some),
            PointObject { Visible: true, PointGeometry.Location: var location } => Numeric((Vector3d)(location * meters), 1f).Map(Some),
            InstanceObject { Visible: true, InsertionPoint: var location } => Numeric((Vector3d)(location * meters), 1f).Map(Some),
            _ => Option<Vector4>.None,
        };

    private static Fin<Vector4> Numeric(Vector3d vector, float weight)
        => Fault.Unless(vector.IsValid && vector.MaximumCoordinate <= float.MaxValue, RhinoReason.OutOfRange, vector)
            .Map(_ => new Vector4((float)vector.X, (float)vector.Y, (float)vector.Z, weight));

    internal static PixelPass Scaled(PixelPass pass, PixelExtent source, PixelExtent size, Sampling sampling)
        => source.Equals(size) ? pass : new PixelPass.Filtered(pass, new ImageFilter.Scale(size, sampling));

    internal static Sampling Sampled(GuideRole role) => role.Map(depth: Sampling.Linear, normal: Sampling.Linear, albedo: Sampling.Linear, objectId: Sampling.Nearest, materialId: Sampling.Nearest);

    // --- [PASSES]

    [SupportedOSPlatform("macos")]
    public IO<IMTLCommandBuffer> Encoded(EffectFrame<IMTLTexture> frame)
        => from extent in IO.lift(PixelExtent.Validated(frame.Extent.Width, frame.Extent.Height))
           let held = Stack.Needs.Guides.Filter(role => frame.Guides.ContainsKey(role.Channel.Id)).Strict()
           from graph in Graph(extent, extent, held, ForegroundMask.Read(frame.Read))
           from gamma in Document.Traverse(Lights.PostProcessGamma).Map(static found => found.Flatten())
           from transfer in IO.lift(gamma.Traverse(static exponent => Transfer.Gamma.Of(exponent)).As())
           from encoder in PassEncoder.For(frame.Write.Device)
           from buffer in encoder.Encode(
               transfer.Filter(_ => graph.Context.Formed).Map(PixelPass (compensated) => new PixelPass.Point(graph.Root, compensated.Decode)).IfNone(graph.Root),
               new FrameTextures(frame.Read, frame.Write, held.ToFrozenDictionary(static role => role, role => frame.Guides[role.Channel.Id])),
               Some<IProgress<double>>(new Reporting(frame.Report)))
           select (IMTLCommandBuffer)buffer;

    public IO<PixelFrame> Rendered(IRenderedFrame frame, Option<PixelExtent> size = default)
        => Prepared(frame, size).Bind(static prepared => PassEncoder.Rendered(prepared.Graph.Root, prepared.Pixels));

    public IO<(EffectGraph Graph, FramePixels Pixels)> Prepared(IRenderedFrame frame, Option<PixelExtent> size = default)
        => frame is GradedFrame kept ? kept.Prepared(this, size) :
           from pixels in frame.Size
           from extent in IO.lift(PixelExtent.Validated(pixels.Width, pixels.Height))
           let target = size.Map(extent.Fitted).IfNone(extent)
           from channels in frame.Channels
           from light in frame.Read(RenderWindow.StandardChannels.RGBA).Map(read => FrameLayers.Framed(read, FrameLayers.Light(Working), extent, extent))
           let held = Stack.Needs.Guides.Filter(role => channels.Holds(role.Channel)).Strict()
           from guides in held.MapM(role => frame.Read(role.Channel.Channel).Map(read => (role, FrameLayers.Framed(read, new PixelContent.Values(), extent, extent))))
           from graph in Graph(extent, target, held, ForegroundMask.Read(light))
           select (graph, new FramePixels(target) { Frame = light, Guides = toHashMap(guides) });
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class Reporting(Func<double, IO<Unit>> report) : IProgress<double> {
    public void Report(double value) => ignore(report(value).RunSafe());
}
