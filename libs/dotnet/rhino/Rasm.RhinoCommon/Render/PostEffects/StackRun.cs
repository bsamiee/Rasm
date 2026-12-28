using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Drawing;
using System.Numerics;
using System.Runtime.Versioning;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Metal;
using Rasm.Metal.Frames;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.PostEffects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StackRun(Option<RhinoDoc> Document, EffectChain Stack) {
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
    public Option<UnitsNet.Length> PrintWidth { get; init; }
    public DisplayDevice Display { get; init; } = DisplayDevice.Srgb;
    public Gamut Working { get; init; } = Gamut.StandardRgb;
    public Option<int> Samples { get; init; }
    public bool Rendering { get; init; }

    [Description("Renderer that draws the pictures, one that denoises where an effect asks for it. Leave unset for the shared one")]
    public Option<MetalRenderer> Renderer { get; init; }
    public Option<Denoise> SourceDenoise { get; init; }
    public Option<HashMap<Guid, ushort>> OwnerIds { get; init; }
    public Option<PipelinePosition> Position { get; init; }

    public Fin<EffectChain> Planned => Position.Map(position => position.Sliced(Stack)).IfNone(Stack);

    // --- [CONTEXT]

    public IO<EffectContext> Context(PixelExtent extent) => IO.lift(Planned).Bind(chain => Scene(extent, extent, chain.Needs.RequestedGuides, None, chain.Needs, None));

    internal IO<EffectGraph> Graph(
        PixelExtent source, PixelExtent size, Seq<GuideRole> held, IO<PixelFrame> subject, EffectNeeds? additional = null,
        Option<Rectangle> window = default, Option<Picture> input = default)
        => IO.lift(Planned).Bind(chain => Graph(chain, source, size, held, subject, Optional(additional), window, input));

    private IO<EffectGraph> Graph(EffectChain chain, PixelExtent source, PixelExtent size, Seq<GuideRole> held, IO<PixelFrame> subject,
        Option<EffectNeeds> additional = default, Option<Rectangle> window = default, Option<Picture> input = default) {
        EffectNeeds needs = additional.Fold(chain.Needs, static (needs, more) => needs + more);
        return Scene(size, source, held, needs.Subject ? Some(subject) : None, needs, window).Bind(context =>
            chain.Graph(Windowed(input.IfNone(static () => new Picture.Frame()), source, size, Sampling.Lanczos, window), context, Files));
    }

    private IO<EffectContext> Scene(
        PixelExtent size, PixelExtent source, Seq<GuideRole> held, Option<IO<PixelFrame>> subject, EffectNeeds needs, Option<Rectangle> window)
        => from view in Camera.Map(static chosen => IO.pure(Some(chosen))).IfNone(() => Document.Traverse(static doc => RenderView.Rendering.Read(doc)).As())
           from camera in Windowed(view, source, size, window)
           from previous in Windowed(PreviousCamera, source, size, window)
           let meters = view.Map(static chosen => (float)LengthUnit.Scale(chosen.Unit, in LengthUnit.Meters))
           from lights in Document.Traverse(doc => Lit(doc, needs.Lights, view)).As()
           from owners in Owned(needs.Owners)
           from foreground in subject.Traverse(static read => read).As()
           let started = Samples.Fold(new EffectContext(size, Working, Display) {
               Window = window.Map(area => (source, area.Location)),
               Depth = Depth,
               PrintWidth = PrintWidth,
               Camera = camera,
               PreviousCamera = previous,
               Lights = lights,
               Owners = owners,
               Subject = foreground.Map(mask => Windowed(Picture.Of(mask), mask.Size, size, Sampling.Linear, window.Filter(_ => mask.Size.Equals(source)))),
               Time = Time,
               Rendering = Rendering,
               Guides = toHashMap(needs.RequestedGuides.Filter(role => held.Exists(kept => kept == role))
                   .Map(role => (role, Windowed(role.Measured(new Picture.Guide(role), source, meters), source, size, Sampled(role), window)))),
           }, static (context, samples) => context with { Samples = samples })
           from entered in IO.lift(Position.Fold(Fin.Succ(started), static (held, position) => held.Bind(context => position.Entered(context))))
           select entered;

    private IO<HashMap<Guid, ushort>> Owned(Seq<Guid> owners)
        => owners.IsEmpty
            ? IO.pure(HashMap<Guid, ushort>())
            : OwnerIds.Match(
                Some: captured => IO.pure(toHashMap(owners.Choose(owner => captured.Find(owner).Map(id => (owner, id))))),
                None: () => IO.lift(() => toHashMap(owners.Choose(owner => Document.Map(doc => (owner, FrameLayers.Channeled(doc, owner)))))).OnMainThread);

    private static IO<Option<Camera>> Windowed(Option<CameraView> view, PixelExtent source, PixelExtent size, Option<Rectangle> window)
        => IO.lift(view.Traverse(camera => window.Match(
            Some: crop => camera.Sized(new Size(source.Width, source.Height)).Bind(full => full.Cropped(crop)),
            None: () => camera.Sized(new Size(size.Width, size.Height))).Bind(static chosen => chosen.Imaging)).As());

    private static Picture Windowed(Picture input, PixelExtent source, PixelExtent size, Sampling sampling, Option<Rectangle> window)
        => window.Match(
            Some: Picture (crop) => new Picture.Filtered(input, new ImageFilter.Crop(crop)),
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

    internal static Picture Scaled(Picture pass, PixelExtent source, PixelExtent size, Sampling sampling)
        => source.Equals(size) ? pass : new Picture.Filtered(pass, new ImageFilter.Scale(size, sampling));

    internal static Sampling Sampled(GuideRole role)
        => role.Map(depth: Sampling.Nearest, normal: Sampling.Linear, albedo: Sampling.Linear, objectId: Sampling.Nearest, materialId: Sampling.Nearest);

    // --- [PASSES]

    [SupportedOSPlatform("macos")]
    public IO<Option<IMTLCommandBuffer>> Encoded(EffectFrame frame, EffectChannels<IMTLTexture> channels) {
        StackRun run = this with {
            Document = frame.Document || Document,
            Position = Some(frame.Position),
            Camera = frame.Camera || Camera,
            PreviousCamera = frame.PreviousCamera || PreviousCamera,
            Time = frame.Time || Time,
            Rendering = frame.Rendering,
        };
        return IO.lift(run.Planned).Bind(chain => chain.Runs ? Pictured(chain) : IO.pure(Option<IMTLCommandBuffer>.None));

        IO<Option<IMTLCommandBuffer>> Pictured(EffectChain chain)
            => from valid in IO.lift(RenderRegion.Within(frame.Extent, frame.Region))
               from extent in IO.lift(PixelExtent.Validated(frame.Extent.Width, frame.Extent.Height))
               let held = chain.Needs.RequestedGuides.Filter(role => channels.Guides.ContainsKey(role.Channel.Id)).Strict()
               from graph in run.Graph(chain, extent, extent, held, ForegroundMask.Read(channels.Read))
               from buffer in graph.Steps.IsEmpty ? IO.pure(Option<IMTLCommandBuffer>.None) : EncodedGraph(graph, held)
               select buffer;

        IO<Option<IMTLCommandBuffer>> EncodedGraph(EffectGraph graph, Seq<GuideRole> held)
            => from renderer in Renderer.Match(Some: IO.pure, None: () => MetalRenderer.For(channels.Write.Device))
               from left in IO.lift(frame.Position.Left(graph))
               from buffer in renderer.Encode(left,
                   new FrameTextures(channels.Read, channels.Write, held.ToFrozenDictionary(static role => role, role => (FrameTexture)channels.Guides[role.Channel.Id])) {
                       Region = Conversions.Present(frame.Region.Size != frame.Extent, frame.Region),
                   },
                   Some<IProgress<double>>(frame))
               select Some<IMTLCommandBuffer>(buffer);
    }

    public IO<PixelFrame> Rendered(IRenderedFrame frame, Option<PixelExtent> size = default)
        => from prepared in Prepared(frame, size)
           from renderer in Renderer.Match(Some: IO.pure, None: static () => MetalRenderer.Default)
           from rendered in renderer.Rendered(prepared.Graph.Root, prepared.Pixels)
           select rendered;

    public IO<(EffectGraph Graph, FramePixels Pixels)> Prepared(IRenderedFrame frame, Option<PixelExtent> size = default)
        => OperatingSystem.IsMacOS() && frame is GradedFrame kept ? kept.Prepared(this, size) :
           from chain in IO.lift(Planned)
           from original in IO.lift(() => frame.Source)
           from source in FrameSource.Capture(original, Working, Some(chain.Needs.RequestedGuides))
           let extent = source.Light.Size
           let target = size.Map(extent.Fitted).IfNone(extent)
           let run = this with { Working = source.Working, OwnerIds = original is FrameSource ? Some(source.RenderIds) : OwnerIds, Camera = Camera || frame.View }
           from graph in run.Graph(chain, extent, target, source.Roles, ForegroundMask.Read(source.Light))
           select (graph, source.Pixels(target));
}
