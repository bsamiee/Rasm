using System.Drawing;
using System.Numerics;
using System.Runtime.Versioning;
using Foundation;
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

    public EffectFiles Files { get; init; } = Document.Map(static doc => Shared with {
        Resolve = path => IO.lift(Fin<string> () => Utilities.FindFile(doc, path, true) switch {
            { Length: > 0 } found => found,
            _ => Fault.Of(RhinoReason.Missing, path),
        }),
    }).IfNone(Shared);
    public Option<NodaTime.Duration> Time { get; init; }
    public Option<CameraView> Camera { get; init; }
    public Option<OutputDepth> Depth { get; init; }
    public DisplayDevice Display { get; init; } = DisplayDevice.Srgb;
    public Gamut Working { get; init; } = Gamut.StandardRgb;
    public Option<int> Samples { get; init; }
    public bool Rendering { get; init; }

    // --- [CONTEXT]

    public IO<EffectContext> Context(PixelExtent extent) => Scene(extent, extent, Stack.Needs.Guides, None);

    internal IO<EffectGraph> Graph(PixelExtent source, PixelExtent size, Seq<GuideRole> held, IO<PixelFrame> subject)
        => Scene(size, source, held, Stack.Needs.Subject ? Some(subject) : None).Bind(context => Stack.Graph(Scaled(new PixelPass.Frame(), source, size, Sampling.Lanczos), context, Files));

    private IO<EffectContext> Scene(PixelExtent size, PixelExtent source, Seq<GuideRole> held, Option<IO<PixelFrame>> subject)
        => from view in Camera.Map(static chosen => IO.pure(Some(chosen))).IfNone(() => Document.Traverse(static doc => new CameraSource.Rendered().Read(doc)).As())
           from camera in IO.lift(view.Traverse(chosen => chosen.Sized(new Size(size.Width, size.Height)).Imaging).As())
           let meters = view.Map(static chosen => (float)LengthUnit.Scale(chosen.Unit, in LengthUnit.Meters))
           from lights in Document.Traverse(Lit).As()
           from foreground in subject.Traverse(identity).As()
           select Samples.Fold(new EffectContext(size, Working, Display) {
               Depth = Depth,
               Camera = camera,
               Lights = lights,
               Owners = toHashMap(Document.ToSeq().Bind(doc => Stack.Needs.Owners.Map(owner => (owner, FrameLayers.Channeled(doc, owner))))),
               Subject = foreground.Map(PixelPass.Of),
               Time = Time,
               Rendering = Rendering,
               Guides = toHashMap(Stack.Needs.Guides.Filter(role => held.Exists(kept => kept == role))
                   .Map(role => (role, Scaled(role.Measured(new PixelPass.Guide(role), source, meters), source, size, Sampled(role))))),
           }, static (context, samples) => context with { Samples = samples });

    private IO<SceneLights> Lit(RhinoDoc doc)
        => use(() => doc.Lights.Sun)
            .Bind(sun => IO.lift(Lighting(doc, Stack.Needs.Lights, sun.Enabled ? Some(-sun.Vector) : None, LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters))))
            .Bracket();

    private static Fin<SceneLights> Lighting(RhinoDoc doc, Seq<Guid> targets, Option<Vector3d> sun, double meters)
        => (sun.Traverse(static direction => Numeric(direction, 0f)).As(),
                targets.Choose(id => Located(doc.Lights.Find(id, ignoreDeleted: true) is >= 0 and var index ? doc.Lights[index] : doc.Objects.FindId(id), meters)
                    .Map(target => Numeric(target.Direction, target.Weight).Map(light => (id, light)))).Traverse(identity).As())
            .Apply(static (sun, lights) => new SceneLights(sun, toHashMap(lights)))
            .As();

    private static Option<(Vector3d Direction, float Weight)> Located(RhinoObject? target, double meters)
        => target switch {
            LightObject { LightGeometry: { IsEnabled: true, IsDirectionalLight: true, Direction: var direction } } => (-direction, 0f),
            LightObject { LightGeometry: { IsEnabled: true, Location: var location } } => ((Vector3d)(location * meters), 1f),
            PointObject { Visible: true, PointGeometry.Location: var location } => ((Vector3d)(location * meters), 1f),
            InstanceObject { Visible: true, InsertionPoint: var location } => ((Vector3d)(location * meters), 1f),
            _ => None,
        };

    private static Fin<Vector4> Numeric(Vector3d vector, float weight)
        => Fault.Unless(vector.IsValid && vector.MaximumCoordinate <= float.MaxValue, RhinoReason.OutOfRange, vector)
            .Map(_ => new Vector4((float)vector.X, (float)vector.Y, (float)vector.Z, weight));

    internal static PixelPass Scaled(PixelPass pass, PixelExtent source, PixelExtent size, Sampling sampling)
        => source.Equals(size) ? pass : new PixelPass.Filtered(pass, new ImageFilter.Scale(size, sampling));

    internal static Sampling Sampled(GuideRole role)
        => role.Map(depth: Sampling.Linear, normal: Sampling.Linear, albedo: Sampling.Linear, objectId: Sampling.Nearest, materialId: Sampling.Nearest);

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

    [SupportedOSPlatform("macos")]
    internal static Fin<Unit> Completed(IMTLCommandBuffer buffer, object subject) {
        buffer.Commit();
        buffer.WaitUntilCompleted();
        return buffer.Status is MTLCommandBufferStatus.Completed
            ? unit
            : Fault.Of(RhinoReason.Unfinished, (subject, buffer.Status), inner: Optional(buffer.Error).Map(static error => Error.New(new NSErrorException(error))));
    }

    public IO<PixelFrame> Rendered(RenderFrame frame, Option<PixelExtent> size = default)
        => from pixels in frame.Size
           from extent in IO.lift(PixelExtent.Validated(pixels.Width, pixels.Height))
           let target = size.Map(extent.Fitted).IfNone(extent)
           from channels in frame.Channels
           from light in frame.Read(RenderWindow.StandardChannels.RGBA).Map(read => FrameLayers.Framed(read, FrameLayers.Light(Working), extent, extent))
           let held = Stack.Needs.Guides.Filter(role => channels.Holds(role.Channel)).Strict()
           from guides in held.MapM(role => frame.Read(role.Channel.Channel).Map(read => (role, FrameLayers.Framed(read, new PixelContent.Values(), extent, extent))))
           from graph in Graph(extent, target, held, ForegroundMask.Read(light))
           from rendered in PassEncoder.Rendered(graph.Root, new FramePixels(target) { Frame = light, Guides = toHashMap(guides) })
           select rendered;
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class Reporting(Func<double, IO<Unit>> report) : IProgress<double> {
    public void Report(double value) => ignore(report(value).RunSafe());
}
