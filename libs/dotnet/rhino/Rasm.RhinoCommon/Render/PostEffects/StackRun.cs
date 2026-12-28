using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.Versioning;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Metal;
using Rasm.Metal.Commands;
using Rasm.Metal.Frames;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.PostEffects;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A chain of effects over rendered light, drawn on a finished frame, in a file of any size, or as an effect of Rhino's render window")]
public sealed record StackRun(Option<RhinoDoc> Document, EffectChain Stack) {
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
    public bool Rendering { get; init; }

    [Description("Whether the picture is one of a panel that follows a person, drawn quickly in place of finished")]
    internal bool Live { get; init; }

    [Description("Adds what a host solves for the effects of a chain at the moment a picture shows, as smoke, clouds or a sea. An effect whose solve failed is left out, and the rest of the picture is drawn")]
    public Func<EffectChain, EffectContext, IO<EffectContext>> Supplied { get; init; } = static (_, context) => IO.pure(context);

    [Description("Hears why an effect was left out, again for each window of a picture drawn in several")]
    public Func<Error, IO<Unit>> Noted { get; init; } = static error => IO.lift(() => Session.Failed(error));

    [Description("Renderer that draws the pictures, one that denoises where an effect asks for it. Leave unset for the shared one")]
    public Option<MetalRenderer> Renderer { get; init; }
    internal IO<MetalRenderer> Drawing => Renderer.Match(Some: IO.pure, None: static () => MetalRenderer.Default);
    [Description("Removes the noise of a finished frame ahead of its effects, unless one of them does")]
    public Option<Denoise> SourceDenoise { get; init; }
    public Option<HashMap<Guid, ushort>> OwnerIds { get; init; }
    public Option<PipelinePosition> Position { get; init; }

    [Description("Depths of the model drawn for this run, by the document and what they look at, which all its windows and pictures share")]
    private AtomHashMap<(uint Document, SceneSight Sight), (Camera Camera, Picture Depth)> Sighted { get; } = AtomHashMap<(uint Document, SceneSight Sight), (Camera Camera, Picture Depth)>();

    public Fin<EffectChain> Planned => Position.Map(position => position.Sliced(Stack)).IfNone(Stack);

    internal StackRun Over(RenderedView view) => this with {
        Document = Some(view.Document),
        Camera = Some(view.Camera),
        PreviousCamera = view.PreviousCamera || PreviousCamera,
        Time = view.Time || Time,
        Shot = view.Shot.Bind(held => held.IsSome ? IO.pure(held) : Shot),
        Noted = view.Noted.IfNone(Noted),
    };

    // --- [CONTEXT]

    public IO<EffectContext> Context(PixelExtent extent) => IO.lift(Planned).Bind(chain => Scene(chain, extent, extent, chain.Needs.RequestedGuides, None, chain.Needs, None, loaded: false));

    internal IO<EffectGraph> Graph(
        PixelExtent source, PixelExtent size, Seq<PlaneRole> held, IO<PixelFrame> subject, EffectNeeds? additional = null, Option<Picture> input = default)
        => IO.lift(Planned).Bind(chain => Graph(chain, source, size, held, subject, Optional(additional), input));

    private IO<EffectGraph> Graph(EffectChain chain, PixelExtent source, PixelExtent size, Seq<PlaneRole> held, IO<PixelFrame> subject,
        Option<EffectNeeds> additional = default, Option<Picture> input = default) {
        EffectNeeds needs = additional.Fold(chain.Needs, static (needs, more) => needs + more);
        return Scene(chain, size, source, held, needs.Subject ? Some(subject) : None, needs, None, loaded: false).Bind(context =>
            chain.Graph(Scaled(input.IfNone(static () => new Picture.Frame()), source, size, Resampling.Lanczos), context, Files));
    }

    private IO<EffectContext> Scene(EffectChain chain,
        PixelExtent size, PixelExtent source, Seq<PlaneRole> held, Option<IO<PixelFrame>> subject, EffectNeeds needs, Option<Rectangle> window, bool loaded, Option<FrameOverview> overview = default)
        => from view in Camera.Map(static chosen => IO.pure(Some(chosen))).IfNone(() => Document.Traverse(static doc => RenderView.Rendering(doc)).As())
           from camera in IO.lift(Windowed(view, source, size, window))
           from previous in IO.lift(Windowed(PreviousCamera, source, size, window))
           let meters = view.Map(static chosen => (float)LengthUnit.Scale(chosen.Unit, in LengthUnit.Meters))
           from lights in Document.Traverse(doc => Lit(doc, needs.Lights, view)).As()
           from owners in Owned(needs.Owners)
           from foreground in subject.Traverse(static read => read).As()
           from shown in IO.lift(foreground.Traverse(mask => window.Filter(_ => mask.Size != source && mask.Size.ShortSide > 1).Match(
               Some: area => Enlarged(Picture.Of(mask), mask.Size, source, area),
               None: () => Fin.Succ(Windowed(Picture.Of(mask), mask.Size, size, Resampling.Linear, window.Filter(_ => mask.Size == source))))).As())
           let started = new EffectContext(size, Working, Display) {
               Window = window.Map(area => (source, area.Location)),
               Depth = Depth,
               PrintWidth = PrintWidth,
               Camera = camera,
               PreviousCamera = previous,
               Lights = lights,
               Owners = owners,
               Subject = shown,
               Time = Time,
               Rendering = Rendering,
               Live = Live,
               Guides = Measured(needs.RequestedGuides, held, static role => new Picture.Guide(role), loaded ? size : source, meters)
                   .Map((role, plane) => Windowed(plane, source, size, Sampled(role), window, loaded)),
           }
           from entered in IO.lift(Position.Fold(Fin.Succ(started), static (held, position) => held.Bind(context => position.Entered(context))))
           from sighted in Sighting(chain, entered)
           from sequence in needs.Shot ? Shot : IO.pure(Option<FrameSequence>.None)
           from shot in sequence.Traverse(frames => FrameArchive.Shot(frames, window.IsSome ? source : size, (frame, asked) => Saved(frame, asked, sighted, source, needs, window, meters))).As()
           from surveyed in IO.lift(overview.Traverse(whole => Overviewed(whole, sighted with { Shot = shot, Subject = foreground.Map(Picture.Of) }, view, source, needs, meters)).As())
           from supplied in Supplied(chain, sighted with { Shot = shot, Overview = surveyed })
           from noted in toSeq(supplied.Solved.Values).Choose(static made => made.Match(Succ: static _ => Option<Error>.None, Fail: static error => Some(error))).IterM(Noted)
           select supplied;

    [Description("The context with the depths its effects look at the model by. They go without those that cannot be drawn, and the reason is heard")]
    private IO<EffectContext> Sighting(EffectChain chain, EffectContext context)
        => (from doc in IO.pure(Document)
            let sights = doc.Map(held => chain.Sights(context).Map(sight => (Document: held.RuntimeSerialNumber, Sight: sight))).IfNone([]).Strict()
            from missing in IO.lift(() => sights.Filter(key => !Sighted.ContainsKey(key)).Map(static key => key.Sight).Strict())
            from drawn in doc.Filter(_ => !missing.IsEmpty).Traverse(held => SightedScene.Read(held, missing).Bind(looks =>
                IO.lift(() => looks.AsIterable().Iter(row => Sighted.TryAdd((held.RuntimeSerialNumber, row.Key), row.Value))))).As()
            from found in IO.lift(() => toHashMap(sights.Choose(key => Sighted.Find(key).Map(seen => (key.Sight, seen)))))
            select context with { Sights = found })
            | @catch(static error => !error.Is(Errors.Cancelled), error => Noted(error).Map(_ => context));

    [Description("All of a frame at the size effects read its far light, depth and lamps at, beside a window of it. Other frames of the shot come at that size too")]
    private Fin<(Picture Input, EffectContext Context)> Overviewed(FrameOverview overview, EffectContext context, Option<CameraView> view, PixelExtent source, EffectNeeds needs, Option<float> meters)
        => from camera in Windowed(view, source, overview.Extent, None)
           from previous in Windowed(PreviousCamera, source, overview.Extent, None)
           select (overview.Light, context with {
               Extent = overview.Extent,
               Window = None,
               Camera = camera,
               PreviousCamera = previous,
               Shot = context.Shot.Map(shot => shot with { Frame = (frame, asked) => shot.Frame(frame, asked || Some(overview.Extent)) }),
               Guides = Measured(needs.RequestedGuides, toSeq(overview.Guides.Keys), role => overview.Guides[role], overview.Extent, meters),
           });

    [Description("Another frame of the shot. In a window it is read as far as the window reaches, where it was saved at the size drawn")]
    private Fin<(Picture Input, EffectContext Context)> Saved(
        FrameArchive frame, Option<PixelExtent> asked, EffectContext context, PixelExtent source, EffectNeeds needs, Option<Rectangle> window, Option<float> meters) {
        Option<Rectangle> part = window.Filter(_ => asked.IsNone);
        Option<Rectangle> near = part.Filter(_ => frame.Extent == source);
        PixelExtent size = asked.IfNone(context.Extent);
        PixelExtent whole = part.IsSome ? source : frame.Extent;
        PixelExtent read = near.IsSome ? size : frame.Extent;
        Seq<PlaneRole> held = frame.Guides.Map(static guide => guide.Plane).Strict();
        Picture light = frame.Deferred(RenderChannel.Rgba, FrameImaging.Light(Working), near);
        return from camera in Windowed(Some(frame.Camera), whole, size, part)
               from previous in Windowed(frame.PreviousCamera, whole, size, part)
               from clean in Cleaning.Traverse(denoise => Cleaned(denoise, light, read, Working, held, Plane)).As()
               select (Placed(clean.Flatten().IfNone(light), Resampling.Lanczos), context with {
                   Extent = size,
                   Window = part.Bind(_ => context.Window),
                   Camera = camera,
                   PreviousCamera = previous,
                   Owners = RenderOwnerId.Unique(frame.Owners).Filter((owner, _) => needs.Owners.Exists(wanted => wanted == owner)),
                   Subject = context.Subject.Map(_ => Windowed(new Picture.Filtered(frame.Subject, new ImageFilter.Scale(whole, Resampling.Linear)), whole, size, Resampling.Linear, part)),
                   Guides = Measured(needs.RequestedGuides, held, Plane, read, meters).Map((role, plane) => Placed(plane, Sampled(role))),
               });

        Picture Plane(PlaneRole role) => RenderGuide.For(role).Map(guide => frame.Deferred(guide.Channel, new PixelContent.Values(), near)).IfNone(new Picture.Guide(role));

        Picture Placed(Picture picture, Resampling sampling) => near.IsSome ? picture : Windowed(Scaled(picture, frame.Extent, whole, sampling), whole, size, sampling, part);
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

    [Description("The part of a small picture of the whole frame that a window shows, as large as the window")]
    private static Fin<Picture> Enlarged(Picture whole, PixelExtent extent, PixelExtent source, Rectangle window) {
        (double across, double down) = ((double)source.Width / extent.Width, (double)source.Height / extent.Height);
        Rectangle part = Rectangle.FromLTRB(int.Max(0, (int)(window.Left / across) - 1), int.Max(0, (int)(window.Top / down) - 1),
            int.Min(extent.Width, (int)double.Ceiling(window.Right / across) + 1), int.Min(extent.Height, (int)double.Ceiling(window.Bottom / down) + 1));
        Rectangle covered = Rectangle.FromLTRB((int)double.Round(part.Left * across, MidpointRounding.ToEven), (int)double.Round(part.Top * down, MidpointRounding.ToEven), (int)double.Round(part.Right * across, MidpointRounding.ToEven), (int)double.Round(part.Bottom * down, MidpointRounding.ToEven));
        return PixelExtent.Validated(covered.Width, covered.Height).Map(size => Cut(new Picture.Filtered(Cut(whole, part), new ImageFilter.Scale(size, Resampling.Linear)), window with { X = window.X - covered.X, Y = window.Y - covered.Y }));
    }

    private static Picture Windowed(Picture input, PixelExtent source, PixelExtent size, Resampling sampling, Option<Rectangle> window, bool loaded = false)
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

    internal static Picture Scaled(Picture pass, PixelExtent source, PixelExtent size, Resampling sampling)
        => source.Equals(size) ? pass : new Picture.Filtered(pass, new ImageFilter.Scale(size, sampling));

    internal static Resampling Sampled(PlaneRole role) => role.IsColor || role == PlaneRole.Normal ? Resampling.Linear : Resampling.Nearest;

    // --- [PASSES]

    [Description("A chain of effects as one effect of Rhino's render window, drawn again as a person changes it, also while the frame renders. The run of each picture can be set up from its document and chain")]
    [SupportedOSPlatform("macos")]
    public static EffectDefinition<EffectChain> Effect(EffectCatalog catalog, Func<Option<RhinoDoc>, EffectChain, IO<StackRun>>? run = null)
        => new(EffectChain.Empty) {
            Start = catalog.Initial,
            Codec = catalog.Info,
            Needs = static stack => stack.Channels,
            Runs = static stack => stack.Runs,
            Gpu = Fin.Succ<Func<EffectChain, EffectFrame, EffectChannels<IMTLTexture>, IO<bool>>>((stack, frame, channels) => (
                from held in run?.Invoke(frame.Document, stack) ?? IO.pure(new StackRun(frame.Document, stack))
                from submission in Scopes.Acquired(held.Encoded(frame, channels))
                from completed in submission.Traverse(static sent => sent.Completed.Uninterrupted).As()
                select submission.IsSome).Bracket()),
        };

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

    [Description("The same run with the cleaning of the frame as its first effect, so windows are drawn and measured through one chain")]
    private Fin<StackRun> Chained
        => Cleaning.Match(
            Some: denoise => from cleaning in EffectCatalog.Standard.Chain(denoise)
                             from placed in Stack.TryInsert(cleaning.Effects[0])
                             from stack in placed.Stack.Applied(new EffectEdit.Move(placed.Edit.Effect.Id, To: 0))
                             select this with { Stack = stack, SourceDenoise = None },
            None: () => Fin.Succ(this));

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

    // --- [WINDOWS]

    [Description("Pictures of a graded frame, each read a part at a time. A small part, and a frame of more than 64 megapixels, are drawn in windows that reach as far as the effects read")]
    public IO<(Seq<PixelReader> Pictures, T Value)> Streams<T>(RenderedView view, Func<EffectGraph, Fin<(Seq<(Picture Pass, ColorEncoding Encoding)> Pictures, T Value)>> choose)
        => from size in view.Frame.Size
           let run = Over(view)
           let window = view.Window.IfNone(new Rectangle(System.Drawing.Point.Empty, size))
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from output in IO.lift(PixelExtent.Validated(window.Width, window.Height))
           from renderer in Drawing
           let fits = WindowedPicture.Fits(extent, renderer)
           from streams in fits && 4L * window.Width * window.Height >= (long)size.Width * size.Height
               ? run.Whole(renderer, view.Frame, Conversions.Present(window.Size != size, window), output, choose)
               : run.Windows(renderer, view.Frame, extent, window, choose)
                   | @catch(error => fits && (error.Only(RhinoReason.Unsupported) || error.HasReason(ImagingReason.Unsupported)), _ => run.Whole(renderer, view.Frame, Some(window), output, choose))
           select streams;

    [Description("Grades a frame and saves it in the format of the extension, a strip at a time at any size. Layers stand beside the grade in an .exr, and under it in a .tif")]
    public IO<Unit> Save(RenderedView view, FilePath path, OutputDepth depth, Option<FrameLayers> layers = default, Option<FileMetadata> metadata = default)
        => from drawn in Streams(view, graph => {
            ColorEncoding encoding = depth.Levels.IsSome ? Display.Encoding : graph.Start.Encoding;
            return Fin.Succ((Seq((graph.Root.Converted(graph.Context.Encoding, encoding), encoding)), (Encoding: encoding, graph.Context.Display)));
        })
           let picture = drawn.Pictures[0]
           from file in layers.Match(
               Some: held => (held with { Working = Working }).Read(view).Bind(beside => Layered(path, depth, held.Naming, picture, drawn.Value.Encoding, beside)),
               None: () => IO.lift(PictureFile.Of(picture, path.To(), depth)))
           let stated = metadata.IfNone(() => FileMetadata.Empty with { Density = PrintWidth.Map(width => picture.Extent.Width / width.Inches) })
           from saved in file.Save(path.To(), drawn.Value.Encoding.Transfer is Transfer.Pq or Transfer.Hlg ? stated with { Mastered = stated.Mastered | Some(drawn.Value.Display) } : stated)
           select saved;

    private IO<PictureFile> Layered(FilePath path, OutputDepth depth, ChannelNaming naming, PixelReader picture, ColorEncoding encoding, Seq<FrameLayer> beside) {
        ExrLayer<PixelReader> grade = naming.Beauty(picture, alpha: true);
        Option<ImageFormat> format = ImageFormat.Of(path.To());
        return format == Some(ImageFormat.Exr)
                ? IO.pure<PictureFile>(new PictureFile.Exr(grade.Cons(beside.Map(static layer => layer.Layer)).Strict(), depth, ExrCompression.Zip, Multipart: true))
            : format == Some(ImageFormat.Tiff)
                ? from renderer in Drawing
                  from file in PictureFile.Document.From(depth, beside.Map(layer => Raster(layer.Layer.Name, layer.Converted(encoding), visible: false))
                      .Add(Raster(grade.Name, picture, visible: true)).Strict(), (pass, extent) => renderer.Rendered(pass, extent))
                  select (PictureFile)file
            : IO.fail<PictureFile>(Fault.Of(RhinoReason.Unsupported, path));

        static DocumentLayer Raster(Option<string> name, PixelReader pixels, bool visible) => new DocumentLayer.Raster(Conversions.Unset(name), pixels, BlendingMode.Normal, 1f, visible);
    }

    private IO<(Seq<PixelReader> Pictures, T Value)> Whole<T>(MetalRenderer renderer, IRenderedFrame frame, Option<Rectangle> part, PixelExtent output,
        Func<EffectGraph, Fin<(Seq<(Picture Pass, ColorEncoding Encoding)> Pictures, T Value)>> choose)
        => from prepared in Prepared(frame)
           from chosen in IO.lift(choose(prepared.Graph))
           from drawn in chosen.Pictures.MapM(picture => Drawn(renderer, part.Fold(picture.Pass, Cut), picture.Encoding, prepared.Pixels, output))
           select (drawn.Map<PixelReader>(static picture => picture), chosen.Value);

    [Description("Refuses a frame too large to draw at once when an effect needs all of it, and names it")]
    public IO<Unit> Drawable(PixelExtent extent)
        => from chain in IO.lift(Planned)
           from renderer in Drawing
           from run in IO.lift(Chained)
           from accepted in unless(WindowedPicture.Fits(extent, renderer), run.Opened(renderer, extent, Wanted(chain), None).Bind(static opened => opened.Picture.Accepts(opened.Chain))).As()
           select unit;

    [Description("This run over a frame of any size, with the chain it draws. Without a frame it tells what can be drawn")]
    private IO<(WindowedPicture Picture, EffectChain Chain)> Opened(MetalRenderer renderer, PixelExtent extent, Seq<RenderGuide> guides, Option<IRenderedFrame> frame) {
        Seq<PlaneRole> roles = guides.Map(static guide => guide.Plane).Strict();
        return from ready in Stack.Effects.Exists(static effect => effect is Effect<Denoise> { Runs: true })
                   ? IO.lift(renderer.Reach(GuidePrefilter.None).Map(static _ => unit).MapFail(static error => Fault.Of(RhinoReason.Unsupported, nameof(Denoise), inner: error))) : unitIO
               from chain in IO.lift(Planned)
               from size in IO.lift(EffectContext.OverviewOf(extent))
               let part = frame.Map(given => Part(chain, given, FrameOverview.Of(given, size, Working, guides)))
               select (new WindowedPicture(extent, renderer, Files, window => (part, window).Apply(static (open, area) => open(area)).As().IfNone(() => Whole(chain)),
                   frame.Match(Some: given => given.Stream(RenderChannel.Rgba, FrameImaging.Light(Working)), None: () => IO.fail<PixelReader>(Fault.Of(RhinoReason.Missing, nameof(IRenderedFrame))))), chain);

        IO<(Picture Input, EffectContext Context, FramePixels Pixels)> Whole(EffectChain chain)
            => Scene(chain, extent, extent, roles, chain.Needs.Subject ? Some(IO.lift(PixelFrame.Row([Vector4.One], new PixelContent.Values()))) : None, chain.Needs, None, loaded: false)
                .Map(context => ((Picture)new Picture.Frame(), context, new FramePixels(extent)));

        Func<Rectangle, IO<(Picture Input, EffectContext Context, FramePixels Pixels)>> Part(EffectChain chain, IRenderedFrame given, FrameOverview overview)
            => window => from size in IO.lift(PixelExtent.Validated(window.Width, window.Height))
                         from light in given.Plane(RenderChannel.Rgba, FrameImaging.Light(Working), window)
                         from planes in guides.MapM(guide => given.Plane(guide.Channel, new PixelContent.Values(), window).Map(plane => (guide.Plane, plane.Rebased())))
                         from context in Scene(chain, size, extent, roles, chain.Needs.Subject ? Some(overview.Subject) : None, chain.Needs, Some(window), loaded: true, Some(overview))
                         select ((Picture)new Picture.Frame(), context, new FramePixels(size) { Frame = light.Rebased(), Guides = toHashMap(planes) });
    }

    private static Picture Cut(Picture pass, Rectangle part) => new Picture.Filtered(pass, new ImageFilter.Crop(part));

    private static IO<PixelFrame> Drawn(MetalRenderer renderer, Picture pass, ColorEncoding encoding, FramePixels pixels, PixelExtent size)
        => renderer.Rendered(pass, pixels with { Extent = size }).Map(frame => frame.As(frame.Content.Encoded(Some(encoding))));

    private IO<(Seq<PixelReader> Pictures, T Value)> Windows<T>(MetalRenderer renderer, IRenderedFrame given, PixelExtent extent, Rectangle window,
        Func<EffectGraph, Fin<(Seq<(Picture Pass, ColorEncoding Encoding)> Pictures, T Value)>> choose)
        => from planned in IO.lift(Planned)
           from frame in IO.lift(() => given.Source)
           from channels in frame.Channels
           from run in IO.lift((this with { Working = frame.Working.IfNone(Working), OwnerIds = frame.Owners.Map(RenderOwnerId.Unique) || OwnerIds }).Chained)
           from opened in run.Opened(renderer, extent, Wanted(planned).Filter(guide => channels.Holds(guide.Channel)).Strict(), Some(frame))
           from drawn in opened.Picture.Through(opened.Chain, window, choose)
           select drawn;
}

[Description("All of a frame at a small size, read a strip at a time once an effect asks for it, and then kept")]
internal sealed record FrameOverview(PixelExtent Extent, Picture Light, IO<PixelFrame> Subject, HashMap<PlaneRole, Picture> Guides) {
    internal static FrameOverview Of(IRenderedFrame frame, PixelExtent size, Gamut working, Seq<RenderGuide> guides) {
        byte[] key = Guid.NewGuid().ToByteArray();
        IO<PixelFrame> light = Read(RenderChannel.Rgba, FrameImaging.Light(working), Resampling.Linear);
        return new(size, Plane(RenderChannel.Rgba, FrameImaging.Light(working), light), light.Bind(static pixels => ForegroundMask.Read(pixels)),
            toHashMap(guides.Map(guide => (guide.Plane, Plane(guide.Channel, new PixelContent.Values(), Read(guide.Channel, new PixelContent.Values(), StackRun.Sampled(guide.Plane)))))));

        Picture Plane(RenderChannel.Standard channel, PixelContent content, IO<PixelFrame> read)
            => new Picture.Image(new PixelSource.Deferred(new XxHash128().Bytes(key).Text(channel.Channel.ToString()).GetCurrentHashAsUInt128(), content, read.Map(static pixels => (PixelReader)pixels)));

        IO<PixelFrame> Read(RenderChannel.Standard channel, PixelContent content, Resampling sampling) {
            Atom<Option<PixelFrame>> held = Atom(Option<PixelFrame>.None);
            return held.ValueIO.Bind(known => known.Match(
                Some: IO.pure,
                None: () => from all in frame.Stream(channel, content)
                            from smaller in IO.lift(all.Reduced(size, averaged: sampling == Resampling.Linear))
                            from read in smaller.Cut()
                            from kept in held.SwapIO(_ => Some(read))
                            select read));
        }
    }
}
