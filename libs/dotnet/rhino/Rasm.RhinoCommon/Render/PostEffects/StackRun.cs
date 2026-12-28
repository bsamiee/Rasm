using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.Editing;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Metal;
using Rasm.Metal.Commands;
using Rasm.Metal.Frames;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.PostEffects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StackDefinition : EffectDefinition<EffectChain> {
    public StackDefinition(EffectCatalog catalog) : base(EffectChain.Empty) {
        Catalog = catalog;
        Needs = static stack => stack.Channels;
        Runs = static stack => stack.Runs;
    }

    public EffectCatalog Catalog {
        get;
        init => (field, Start, Codec) = (value, value.Initial, value.Info);
    }

    public Func<Option<RhinoDoc>, EffectChain, IO<StackRun>> Run { get; init; } = static (document, stack) => IO.pure(new StackRun(document, stack));

    [SupportedOSPlatform("macos")]
    internal static EffectDefinition<EffectChain> Effect<TSelf>() where TSelf : IDefined<StackDefinition> {
        StackDefinition definition = TSelf.Definition;
        return definition.Gpu.IsSucc ? definition : definition with {
            Gpu = Fin.Succ<Func<EffectChain, EffectFrame, EffectChannels<IMTLTexture>, IO<bool>>>((stack, frame, channels) => (
                from run in definition.Run(frame.Document, stack)
                from submission in Scopes.Acquired(run.Encoded(frame, channels))
                from completed in submission.Traverse(static held => held.Completed.Uninterrupted).As()
                select submission.IsSome).Bracket()),
        };
    }
}

[SupportedOSPlatform("macos")]
public abstract class StackEffect<TSelf> : DefinedEffect<TSelf, EffectChain>, IDefined<EffectDefinition<EffectChain>>
    where TSelf : StackEffect<TSelf>, IDefined<StackDefinition>, new() {
    static EffectDefinition<EffectChain> IDefined<EffectDefinition<EffectChain>>.Definition => StackDefinition.Effect<TSelf>();
}

public sealed record StackRun(Option<RhinoDoc> Document, EffectChain Stack) {
    private const long DrawnPixels = 1L << 26;
    private const long HeldBytes = 1L << 30;

    private static EffectFiles Shared { get; } = EffectFiles.Create();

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

    [Description("Reads the shot the frame belongs to, asked for once an effect reads other frames of it. Without one every frame is the one drawn")]
    public IO<Option<FrameSequence>> Shot { get; init; } = IO.pure(Option<FrameSequence>.None);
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
    internal IO<MetalRenderer> Drawing => Renderer.Match(Some: IO.pure, None: static () => MetalRenderer.Default);
    [Description("Removes the noise of a finished frame ahead of its effects, unless one of them does")]
    public Option<Denoise> SourceDenoise { get; init; }
    public Option<HashMap<Guid, ushort>> OwnerIds { get; init; }
    public Option<PipelinePosition> Position { get; init; }
    private Option<Func<GuidePrefilter, Fin<EffectReach>>> Reaching { get; init; }

    public Fin<EffectChain> Planned => Position.Map(position => position.Sliced(Stack)).IfNone(Stack);

    // --- [CONTEXT]

    public IO<EffectContext> Context(PixelExtent extent) => IO.lift(Planned).Bind(chain => Scene(extent, extent, chain.Needs.RequestedGuides, None, chain.Needs, None, loaded: false));

    internal IO<EffectGraph> Graph(
        PixelExtent source, PixelExtent size, Seq<PlaneRole> held, IO<PixelFrame> subject, EffectNeeds? additional = null,
        Option<Rectangle> window = default, Option<Picture> input = default)
        => IO.lift(Planned).Bind(chain => Graph(chain, source, size, held, subject, Optional(additional), window, input));

    private IO<EffectGraph> Graph(EffectChain chain, PixelExtent source, PixelExtent size, Seq<PlaneRole> held, IO<PixelFrame> subject,
        Option<EffectNeeds> additional = default, Option<Rectangle> window = default, Option<Picture> input = default, bool loaded = false) {
        EffectNeeds needs = additional.Fold(chain.Needs, static (needs, more) => needs + more);
        return Scene(size, source, held, needs.Subject ? Some(subject) : None, needs, window, loaded).Bind(context =>
            chain.Graph(Windowed(input.IfNone(static () => new Picture.Frame()), source, size, Sampling.Lanczos, window, loaded), context, Files));
    }

    private IO<EffectContext> Scene(
        PixelExtent size, PixelExtent source, Seq<PlaneRole> held, Option<IO<PixelFrame>> subject, EffectNeeds needs, Option<Rectangle> window, bool loaded)
        => from view in Camera.Map(static chosen => IO.pure(Some(chosen))).IfNone(() => Document.Traverse(static doc => RenderView.Rendering.Read(doc)).As())
           from camera in IO.lift(Windowed(view, source, size, window))
           from previous in IO.lift(Windowed(PreviousCamera, source, size, window))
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
               Denoiser = Reaching,
               Reads = Some<Func<ImageFilter, Fin<EffectReach>>>(MetalRenderer.FilterReach),
               Guides = Measured(needs.RequestedGuides, held, static role => new Picture.Guide(role), loaded ? size : source, meters)
                   .Map((role, plane) => Windowed(plane, source, size, Sampled(role), window, loaded)),
           }, static (context, samples) => context with { Samples = samples })
           from entered in IO.lift(Position.Fold(Fin.Succ(started), static (held, position) => held.Bind(context => position.Entered(context))))
           from sequence in needs.Shot ? Shot : IO.pure(Option<FrameSequence>.None)
           from shot in sequence.Traverse(frames => SavedFrame.Opened(frames, window.IsSome ? source : size, (frame, asked) => Saved(frame, asked, entered, source, needs, window, meters))).As()
           select entered with { Shot = shot };

    private Fin<(Picture Input, EffectContext Context)> Saved(
        SavedFrame frame, Option<PixelExtent> asked, EffectContext context, PixelExtent source, EffectNeeds needs, Option<Rectangle> window, Option<float> meters) {
        Option<Rectangle> part = window.Filter(_ => asked.IsNone);
        PixelExtent size = asked.IfNone(context.Extent);
        PixelExtent whole = part.IsSome ? source : frame.Extent;
        Seq<PlaneRole> held = frame.Guides.Map(static guide => guide.Plane).Strict();
        Picture light = frame.Plane(RenderChannel.Rgba, FramePlanes.Light(Working));
        return from camera in Windowed(Some(frame.Camera), whole, size, part)
               from previous in Windowed(frame.PreviousCamera, whole, size, part)
               from clean in Cleaning.Traverse(denoise => Cleaned(denoise, light, frame.Extent, Working, held, Plane)).As()
               select (Placed(clean.Flatten().IfNone(light), Sampling.Lanczos), context with {
                   Extent = size,
                   Window = part.Bind(_ => context.Window),
                   Camera = camera,
                   PreviousCamera = previous,
                   Owners = frame.Owners.Filter((owner, _) => needs.Owners.Exists(wanted => wanted == owner)),
                   Subject = context.Subject.Map(_ => Windowed(new Picture.Filtered(frame.Subject(Working), new ImageFilter.Scale(whole, Sampling.Linear)), whole, size, Sampling.Linear, part)),
                   Guides = Measured(needs.RequestedGuides, held, Plane, frame.Extent, meters).Map((role, plane) => Placed(plane, Sampled(role))),
               });

        Picture Plane(PlaneRole role) => RenderGuide.For(role).Map(guide => frame.Plane(guide.Channel, new PixelContent.Values())).IfNone(new Picture.Guide(role));

        Picture Placed(Picture picture, Sampling sampling) => Windowed(Scaled(picture, frame.Extent, whole, sampling), whole, size, sampling, part);
    }

    private static HashMap<PlaneRole, Picture> Measured(Seq<PlaneRole> wanted, Seq<PlaneRole> held, Func<PlaneRole, Picture> plane, PixelExtent extent, Option<float> meters)
        => toHashMap(wanted.Filter(role => held.Exists(kept => kept == role)).Map(role => (role, role.Measured(plane(role), extent, meters))));

    private IO<HashMap<Guid, ushort>> Owned(Seq<Guid> owners)
        => owners.IsEmpty
            ? IO.pure(HashMap<Guid, ushort>())
            : OwnerIds.Match(
                Some: captured => IO.pure(toHashMap(owners.Choose(owner => captured.Find(owner).Map(id => (owner, id))))),
                None: () => IO.lift(() => toHashMap(owners.Choose(owner => Document.Map(doc => (owner, RenderOwnerId.Channeled(doc, owner)))))).OnMainThread);

    private static Fin<Option<Camera>> Windowed(Option<CameraView> view, PixelExtent source, PixelExtent size, Option<Rectangle> window)
        => view.Traverse(camera => window.Match(
            Some: crop => camera.Sized(new Size(source.Width, source.Height)).Bind(full => full.Cropped(crop)),
            None: () => camera.Sized(new Size(size.Width, size.Height))).Bind(static chosen => chosen.Imaging)).As();

    private static Picture Windowed(Picture input, PixelExtent source, PixelExtent size, Sampling sampling, Option<Rectangle> window, bool loaded = false)
        => loaded ? input : window.Match(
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

    internal static Sampling Sampled(PlaneRole role) => role.IsColor || role == PlaneRole.Normal ? Sampling.Linear : Sampling.Nearest;

    // --- [PASSES]

    [SupportedOSPlatform("macos")]
    public IO<Option<Submission>> Encoded(EffectFrame frame, EffectChannels<IMTLTexture> channels) {
        StackRun run = this with {
            Document = frame.Document || Document,
            Position = Some(frame.Position),
            Camera = frame.Camera || Camera,
            PreviousCamera = frame.PreviousCamera || PreviousCamera,
            Time = frame.Time || Time,
            Rendering = frame.Rendering,
        };
        return IO.lift(run.Planned).Bind(chain => chain.Runs ? Pictured(chain) : IO.pure(Option<Submission>.None));

        IO<Option<Submission>> Pictured(EffectChain chain)
            => from valid in IO.lift(RenderRegion.Within(frame.Extent, frame.Region))
               from extent in IO.lift(PixelExtent.Validated(frame.Extent.Width, frame.Extent.Height))
               let held = chain.Guides.Filter(guide => channels.Guides.ContainsKey(guide.Channel.Id)).Strict()
               from graph in run.Graph(chain, extent, extent, held.Map(static guide => guide.Plane), ForegroundMask.Read(channels.Read))
               from submission in graph.Steps.IsEmpty ? IO.pure(Option<Submission>.None) : Submitted(graph, held)
               select submission;

        IO<Option<Submission>> Submitted(EffectGraph graph, Seq<RenderGuide> held)
            => from renderer in Renderer.Match(Some: IO.pure, None: () => MetalRenderer.For(channels.Write.Device))
               from left in IO.lift(frame.Position.Left(graph))
               from submission in renderer.Submit(left,
                   new FrameTextures(channels.Read, channels.Write, held.ToFrozenDictionary(static guide => guide.Plane, guide => (FrameTexture)channels.Guides[guide.Channel.Id])) {
                       Region = Conversions.Present(frame.Region.Size != frame.Extent, frame.Region),
                       Pace = frame.Rendering ? WorkPace.Shared : WorkPace.Frame, Settled = true,
                   },
                   progress: Some<IProgress<double>>(frame))
               select Some(submission);
    }

    public IO<PixelFrame> Rendered(IRenderedFrame frame, Option<PixelExtent> size = default)
        => from prepared in Prepared(frame, size)
           from renderer in Drawing
           from rendered in renderer.Rendered(prepared.Graph.Root, prepared.Pixels)
           select rendered;

    public IO<(EffectGraph Graph, FramePixels Pixels)> Prepared(IRenderedFrame frame, Option<PixelExtent> size = default)
        => OperatingSystem.IsMacOS() && frame is GradedFrame kept ? kept.Prepared(this, size) :
           from chain in IO.lift(Planned)
           from original in IO.lift(() => frame.Source)
           from source in FrameSource.Capture(original, Working, Some(Wanted(chain)))
           let extent = source.Light.Size
           let target = size.Map(extent.Fitted).IfNone(extent)
           let run = this with { Working = source.Working, OwnerIds = original.Owners.Map(_ => source.RenderIds) || OwnerIds, Camera = Camera || frame.View }
           from clean in Cleans ? run.Cleaned(source) : IO.pure(Option<PixelFrame>.None)
           from graph in run.Graph(chain, extent, target, source.Roles, ForegroundMask.Read(source.Light), input: clean.Map(Picture.Of))
           select (graph, source.Pixels(target));

    // --- [NOISE]

    internal bool Cleans => !Rendering && Stack.Effects.Exists(static effect => effect.Runs) && !Stack.Effects.Exists(static effect => effect is Effect<Denoise>);

    private Option<Denoise> Cleaning => SourceDenoise.Filter(_ => Cleans);

    private bool Measures
        => (Cleaning.ToSeq() + Stack.Effects.Choose(static effect => effect is Effect<Denoise> { Runs: true } held ? Some(held.State) : None)).Exists(static denoise => denoise.InputScale.IsNone);

    private Seq<RenderGuide> Wanted(EffectChain chain)
        => (chain.Guides + Cleaning.Map(static denoise => denoise.Guides.Roles.Choose(RenderGuide.For)).IfNone([])).Distinct().Strict();

    internal IO<Option<PixelFrame>> Cleaned(FrameSource source)
        => SourceDenoise.Filter(_ => !Rendering).Traverse(denoise => Cleaned(source, denoise)).As().Map(static frame => frame.Flatten())
            | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled),
                static error => IO.lift(() => Session.Failed(error)).Map(static _ => Option<PixelFrame>.None));

    private IO<Option<PixelFrame>> Cleaned(FrameSource source, Denoise denoise) {
        PixelExtent extent = source.Light.Size;
        return from cleaned in IO.lift(Cleaned(denoise, new Picture.Frame(), extent, source.Working, source.Roles, static role => new Picture.Guide(role)))
               from renderer in Drawing
               from filtered in cleaned.Traverse(pass => renderer.Rendered(pass, source.Pixels(extent)).Map(frame => frame.As(frame.Content.Encoded(source.Light.Content.Encoding)))).As()
               select filtered;
    }

    private Fin<Option<Picture>> Cleaned(Denoise denoise, Picture light, PixelExtent extent, Gamut working, Seq<PlaneRole> held, Func<PlaneRole, Picture> plane)
        => denoise.Pass(light, new EffectContext(extent, working, Display) { Guides = Measured(denoise.Guides.Roles, held, plane, extent, None) })
            .Map(static result => result.Bind(static effect => effect is EffectResult.Replacement picture ? Some(picture.Pass) : None));

    private Fin<StackRun> Stated(float scale) {
        return Stack.Edited(static effect => effect is Effect<Denoise>, Stack.Effects.Choose(effect => effect is Effect<Denoise> held ? Some<Effect>(held with { State = Sharing(held.State) }) : None))
            .Map(stack => this with { Stack = stack, SourceDenoise = SourceDenoise.Map(Sharing) });

        Denoise Sharing(Denoise denoise) => denoise with { InputScale = denoise.InputScale || Some(scale) };
    }

    private static Fin<EffectReach> Reach(MetalRenderer renderer, Denoise denoise, PixelExtent extent)
        => denoise.Resolution.IsSome
            ? Fault.Of(RhinoReason.Unsupported, (extent, denoise))
            : renderer.DenoiserReach(denoise.Guides.Roles.IsEmpty ? GuidePrefilter.None : denoise.Prefilter)
                .MapFail(error => Fault.Of(RhinoReason.Unsupported, (extent, denoise), inner: error));

    [Description("Factor that brings the light of a whole picture to middle gray, by the log mean of blocks of 16 pixels as the denoiser takes it from a picture in one piece")]
    private static IO<float> Scale(IRenderedFrame frame, Gamut working)
        => from light in frame.Stream(RenderChannel.Rgba, FramePlanes.Light(working))
           from size in IO.lift(PixelExtent.Validated((light.Extent.Width + 15) / 16, (light.Extent.Height + 15) / 16))
           from blocks in IO.lift(light.Reduced(size))
           from means in blocks.Read(blocks.Window)
           select (float)double.Exp2(-Enumerable.Range(0, size.Width * size.Height).Select(index => Vector3.Dot(working.Luminance, means[index].AsVector3()))
               .Where(static mean => mean is > 1e-8f and < float.PositiveInfinity).Select(static mean => double.Log2(mean / Metering.MiddleGray)).DefaultIfEmpty().Average());

    // --- [WINDOWS]

    [Description("Pictures of a graded frame, each read a part at a time. A small part, and a frame of more than 64 megapixels, are drawn in windows that reach as far as the effects read")]
    public IO<(Seq<PixelStream> Pictures, T Value)> Streams<T>(RenderedView view, Func<EffectGraph, Fin<(Seq<(Picture Pass, ColorEncoding Encoding)> Pictures, T Value)>> choose) {
        StackRun run = this with {
            Document = Some(view.Document),
            Camera = Some(view.Camera),
            PreviousCamera = view.PreviousCamera || PreviousCamera,
            Time = view.Time || Time,
            Shot = view.Shot.Bind(held => held.IsSome ? IO.pure(held) : Shot),
        };
        return from size in view.Frame.Size
               let window = view.Window.IfNone(new Rectangle(System.Drawing.Point.Empty, size))
               from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
               from output in IO.lift(PixelExtent.Validated(window.Width, window.Height))
               from renderer in Drawing
               let fits = Fits(renderer, extent)
               from streams in fits && 4L * window.Width * window.Height >= (long)size.Width * size.Height
                   ? run.Whole(renderer, view.Frame, Conversions.Present(window.Size != size, window), output, choose)
                   : run.Windows(renderer, view.Frame, extent, window, output, choose)
                       | @catch(error => fits && error.Only(RhinoReason.Unsupported), _ => run.Whole(renderer, view.Frame, Some(window), output, choose))
               select streams;
    }

    private IO<(Seq<PixelStream> Pictures, T Value)> Whole<T>(MetalRenderer renderer, IRenderedFrame frame, Option<Rectangle> part, PixelExtent output,
        Func<EffectGraph, Fin<(Seq<(Picture Pass, ColorEncoding Encoding)> Pictures, T Value)>> choose)
        => from prepared in Prepared(frame)
           from chosen in IO.lift(choose(prepared.Graph))
           from drawn in chosen.Pictures.MapM(picture => Drawn(renderer, part.Fold(picture.Pass, Cut), picture.Encoding, prepared.Pixels, output))
           select (drawn.Map<PixelStream>(static picture => picture), chosen.Value);

    [Description("Refuses a frame too large to draw at once when an effect, or removing the noise, needs all of it, and names them")]
    public IO<Unit> Drawable(PixelExtent extent)
        => from chain in IO.lift(Planned)
           from renderer in Drawing
           from reached in unless(Fits(renderer, extent), Reached(renderer, extent, Wanted(chain)).Map(static _ => unit)).As()
           select unit;

    private static bool Fits(MetalRenderer renderer, PixelExtent extent)
        => (long)extent.Width * extent.Height <= DrawnPixels && extent.Width <= renderer.Largest.Width && extent.Height <= renderer.Largest.Height;

    private IO<(EffectGraph Graph, EffectReach Reach, Func<Rectangle, Seq<Rectangle>> Cells)> Reached(MetalRenderer renderer, PixelExtent extent, Seq<RenderGuide> held)
        => from clean in IO.lift(() => Cleaning.Traverse(denoise => Reach(renderer, denoise, extent)).As())
           from run in IO.lift((this with { Reaching = Some<Func<GuidePrefilter, Fin<EffectReach>>>(renderer.DenoiserReach) }).Stated(1f))
           from chain in IO.lift(run.Planned)
           from graph in run.Graph(chain, extent, extent, held.Map(static guide => guide.Plane), Unbounded<PixelFrame>(chain.Effects.Filter(static effect => effect.Needs.Subject)))
           from reach in graph.Reach.Match(Some: IO.pure, None: () => Unbounded<EffectReach>(graph.Unbounded))
           let whole = clean.Fold(reach, static (sum, more) => sum + more)
           from cells in IO.lift(Cells(renderer.Largest, whole))
           select (graph, whole, cells);

    private static Picture Cut(Picture pass, Rectangle part) => new Picture.Filtered(pass, new ImageFilter.Crop(part));

    private static IO<PixelFrame> Drawn(MetalRenderer renderer, Picture pass, ColorEncoding encoding, FramePixels pixels, PixelExtent size)
        => renderer.Rendered(pass, pixels with { Extent = size }).Map(frame => frame.As(frame.Content.Encoded(Some(encoding))));

    private IO<(Seq<PixelStream> Pictures, T Value)> Windows<T>(MetalRenderer renderer, IRenderedFrame given, PixelExtent extent, Rectangle window, PixelExtent output,
        Func<EffectGraph, Fin<(Seq<(Picture Pass, ColorEncoding Encoding)> Pictures, T Value)>> choose)
        => from planned in IO.lift(Planned)
           from frame in IO.lift(() => given.Source)
           from channels in frame.Channels
           let held = Wanted(planned).Filter(guide => channels.Holds(guide.Channel)).Strict()
           let run = this with { Working = frame.Working.IfNone(Working), OwnerIds = frame.Owners.Map(RenderOwnerId.Unique) || OwnerIds }
           from reached in run.Reached(renderer, extent, held)
           from chosen in IO.lift(choose(reached.Graph))
           from scale in run.Measures ? Scale(frame, run.Working) : IO.pure(1f)
           from stated in IO.lift(run.Stated(scale))
           from chain in IO.lift(stated.Planned)
           let drawn = Atom(Option<(Rectangle Part, Seq<PixelFrame> Frames)>.None)
           let ahead = int.Max(1, (int)long.Min(2L * reached.Reach.Pixels, HeldBytes / (16L * output.Width * int.Max(1, chosen.Pictures.Count))))
           select (chosen.Pictures.Map((picture, index) => PixelStream.Declared(output, Cut(picture.Pass, window).Content.Encoded(Some(picture.Encoding))) with {
               Read = region => from latest in drawn.ValueIO
                                from found in latest.Filter(row => row.Part.Contains(region)).Match(
                                    Some: static row => IO.pure(row.Frames),
                                    None: () => {
                                        Rectangle part = region with { Height = int.Clamp(ahead, region.Height, output.Height - region.Y) };
                                        return stated.Part(renderer, chain, frame, extent, held, reached.Reach, reached.Cells, window.Location, part, output, graph => choose(graph).Map(static held => held.Pictures))
                                            .Bind(frames => drawn.SwapIO(_ => Some((part, frames))).Map(_ => frames));
                                    })
                                select found[index],
           }).Strict(), chosen.Value);

    private static IO<T> Unbounded<T>(Seq<Effect> effects) => IO.fail<T>(Fault.Of(RhinoReason.Unsupported, effects.Map(static effect => effect.Kind.Key).Distinct().Strict()));

    internal static Fin<Func<Rectangle, Seq<Rectangle>>> Cells(PixelExtent largest, EffectReach reach) {
        long margin = 2L * (reach.Pixels + reach.Grid - 1L);
        long drawn = long.Min(long.Min(largest.Width, largest.Height), long.Max((long)double.Sqrt(DrawnPixels), margin + margin / 2L));
        return Fault.Unless(drawn > margin, RhinoReason.OutOfRange, reach).Map<Func<Rectangle, Seq<Rectangle>>>(_ => part => {
            int down = (int)((part.Height - 1L) / (drawn - margin) + 1L);
            int height = (part.Height - 1) / down + 1;
            int width = (int)(long.Min(largest.Width, drawn * drawn / (height + margin)) - margin);
            return toSeq(from top in Enumerable.Sequence(part.Top, part.Bottom - 1, height)
                         from left in Enumerable.Sequence(part.Left, part.Right - 1, width)
                         select Rectangle.Intersect(part, new Rectangle(left, top, width, height))).Strict();
        });
    }

    internal static Rectangle Widened(Rectangle cell, EffectReach reach, PixelExtent extent)
        => Rectangle.FromLTRB(
            int.Max(0, cell.Left - reach.Pixels) / reach.Grid * reach.Grid, int.Max(0, cell.Top - reach.Pixels) / reach.Grid * reach.Grid,
            (int)long.Min(extent.Width, ((long)cell.Right + reach.Pixels + reach.Grid - 1L) / reach.Grid * reach.Grid),
            (int)long.Min(extent.Height, ((long)cell.Bottom + reach.Pixels + reach.Grid - 1L) / reach.Grid * reach.Grid));

    private IO<Seq<PixelFrame>> Part(MetalRenderer renderer, EffectChain chain, IRenderedFrame frame, PixelExtent extent, Seq<RenderGuide> held, EffectReach reach,
        Func<Rectangle, Seq<Rectangle>> cells, System.Drawing.Point origin, Rectangle part, PixelExtent output,
        Func<EffectGraph, Fin<Seq<(Picture Pass, ColorEncoding Encoding)>>> choose) {
        return from size in IO.lift(PixelExtent.Validated(part.Width, part.Height))
               from rows in cells(part with { X = part.X + origin.X, Y = part.Y + origin.Y }).MapM(cell => Cell(cell).Map(frames => (Cell: cell, Frames: frames)))
               select rows.Head.Map(static row => row.Frames).IfNone([]).Map((first, index) => new PixelFrame(part.Location, size, output, first.Content, block => rows.Iter(row =>
                   row.Frames[index].View.Span.CopyTo(MemoryMarshal.Cast<float, Vector4>(block).AsSpan2D(size.Height, size.Width)
                       .Slice(row.Cell.Y - origin.Y - part.Y, row.Cell.X - origin.X - part.X, row.Cell.Height, row.Cell.Width))))).Strict();

        IO<Seq<PixelFrame>> Cell(Rectangle cell)
            => from drawn in IO.pure(Widened(cell, reach, extent))
               from size in IO.lift(PixelExtent.Validated(drawn.Width, drawn.Height))
               from shown in IO.lift(PixelExtent.Validated(cell.Width, cell.Height))
               from light in frame.Plane(RenderChannel.Rgba, FramePlanes.Light(Working), drawn)
               from guides in held.MapM(guide => frame.Plane(guide.Channel, new PixelContent.Values(), drawn).Map(plane => (guide.Plane, plane.Rebased())))
               from clean in IO.lift(Cleaning.Traverse(denoise => Cleaned(
                   denoise, new Picture.Frame(), size, Working, held.Map(static guide => guide.Plane), static role => new Picture.Guide(role))).As())
               from graph in Graph(chain, extent, size, held.Map(static guide => guide.Plane), Unbounded<PixelFrame>([]), window: Some(drawn), input: clean.Flatten(), loaded: true)
               from pictures in IO.lift(choose(graph))
               from frames in pictures.MapM(picture => Drawn(renderer, Cut(picture.Pass, cell with { X = cell.X - drawn.X, Y = cell.Y - drawn.Y }), picture.Encoding,
                   new FramePixels(size) { Frame = light.Rebased(), Guides = toHashMap(guides) }, shown))
               select frames;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public static class StackEffect {
    public static StateSource<EffectChain> Of<TSelf>(RhinoDoc doc) where TSelf : StackEffect<TSelf>, IDefined<StackDefinition>, new()
        => StateSource.Of(
            EffectList.State<TSelf, EffectChain>(doc),
            EffectList.Changed(doc).Feed,
            commit => Commits.Commit(doc, commit.Name,
                    from current in EffectList.State<TSelf, EffectChain>(doc)
                    from next in IO.lift(commit.Change(current))
                    from written in Write<TSelf>(doc, next)
                    select unit, echo: true)
                .Map(unit));

    public static IO<Unit> Write<TSelf>(RhinoDoc doc, EffectChain stack, params Seq<Step<RenderSettings>> steps)
        where TSelf : StackEffect<TSelf>, IDefined<StackDefinition>, new()
        => IO.lift(ListEdit.State<TSelf, EffectChain>(stack))
            .Bind(edit => RenderSettingsSource.Edit(doc, EffectList.Staged(edit) + steps));
}

public static class PipelinePositionImaging {
    extension(PipelinePosition position) {
        public bool Forms => position.Stage is not PostEffectType.Early || position.ToneMapper == Some(PostEffectUuids.ToneMapper_Clamp);

        public EffectStage From => position.Stage is PostEffectType.Late ? EffectStage.Display : EffectStage.SceneLight;

        public EffectStage Through => position.Forms ? EffectStage.Display : EffectStage.SceneLight;

        public bool Holds(Effect effect) => effect.Kind.Stage >= position.From && effect.Kind.Stage <= position.Through;

        public Fin<EffectChain> Sliced(EffectChain stack)
            => stack.Effects.ForAll(effect => position.Holds(effect)) ? stack : EffectChain.Validated(stack.Effects.Filter(effect => position.Holds(effect)).Strict(), stack.Unread);

        public Fin<EffectContext> Entered(EffectContext context)
            => Signal(position.Applied).Map(applied => applied.Match(
                Some: signal => context with { Signal = signal, DisplayReferred = true },
                None: () => context with { DisplayReferred = position.Stage is PostEffectType.Late }));

        public Fin<Picture> Left(EffectGraph graph)
            => (Signal(position.Applied), Signal(position.Pending)).Apply((applied, pending) => applied.Match(
                Some: signal => graph.Root.Converted(graph.Context.Encoding, graph.Context.Encoding with { Transfer = signal }),
                None: () => pending.Filter(_ => graph.Context.Signal is not Transfer.Linear)
                    .Fold(graph.Root, static Picture (root, gamma) => new Picture.Point(root, gamma.Decode)))).As();
    }

    private static Fin<Option<Transfer.Gamma>> Signal(Option<float> gamma) => gamma.Traverse(static exponent => Transfer.Gamma.Of(exponent)).As();
}
