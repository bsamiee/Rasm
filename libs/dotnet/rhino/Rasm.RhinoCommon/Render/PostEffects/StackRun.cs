using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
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
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.PostEffects;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A chain of effects over rendered light, drawn on a finished frame, in a file of any size, or as an effect of Rhino's render window")]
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

    internal StackRun Over(RenderedView view) => this with {
        Document = Some(view.Document),
        Camera = Some(view.Camera),
        PreviousCamera = view.PreviousCamera || PreviousCamera,
        Time = view.Time || Time,
        Shot = view.Shot.Bind(held => held.IsSome ? IO.pure(held) : Shot),
    };

    // --- [CONTEXT]

    public IO<EffectContext> Context(PixelExtent extent) => IO.lift(Planned).Bind(chain => Scene(extent, extent, chain.Needs.RequestedGuides, None, chain.Needs, None, loaded: false));

    internal IO<EffectGraph> Graph(
        PixelExtent source, PixelExtent size, Seq<PlaneRole> held, IO<PixelFrame> subject, EffectNeeds? additional = null,
        Option<Rectangle> window = default, Option<Picture> input = default)
        => IO.lift(Planned).Bind(chain => Graph(chain, source, size, held, subject, Optional(additional), window, input));

    private IO<EffectGraph> Graph(EffectChain chain, PixelExtent source, PixelExtent size, Seq<PlaneRole> held, IO<PixelFrame> subject,
        Option<EffectNeeds> additional = default, Option<Rectangle> window = default, Option<Picture> input = default, bool loaded = false, Option<FrameOverview> overview = default) {
        EffectNeeds needs = additional.Fold(chain.Needs, static (needs, more) => needs + more);
        return Scene(size, source, held, needs.Subject ? Some(subject) : None, needs, window, loaded, overview).Bind(context =>
            chain.Graph(Windowed(input.IfNone(static () => new Picture.Frame()), source, size, Sampling.Lanczos, window, loaded), context, Files));
    }

    private IO<EffectContext> Scene(
        PixelExtent size, PixelExtent source, Seq<PlaneRole> held, Option<IO<PixelFrame>> subject, EffectNeeds needs, Option<Rectangle> window, bool loaded, Option<FrameOverview> overview = default)
        => from view in Camera.Map(static chosen => IO.pure(Some(chosen))).IfNone(() => Document.Traverse(static doc => RenderView.Rendering.Read(doc)).As())
           from camera in IO.lift(Windowed(view, source, size, window))
           from previous in IO.lift(Windowed(PreviousCamera, source, size, window))
           let meters = view.Map(static chosen => (float)LengthUnit.Scale(chosen.Unit, in LengthUnit.Meters))
           from lights in Document.Traverse(doc => Lit(doc, needs.Lights, view)).As()
           from owners in Owned(needs.Owners)
           from foreground in subject.Traverse(static read => read).As()
           from shown in IO.lift(foreground.Traverse(mask => window.Filter(_ => mask.Size != source && mask.Size.ShortSide > 1).Match(
               Some: area => Enlarged(Picture.Of(mask), mask.Size, source, area),
               None: () => Fin.Succ(Windowed(Picture.Of(mask), mask.Size, size, Sampling.Linear, window.Filter(_ => mask.Size == source))))).As())
           let started = Samples.Fold(new EffectContext(size, Working, Display) {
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
               Denoiser = Reaching,
               Reads = Some<Func<ImageFilter, Fin<EffectReach>>>(MetalRenderer.FilterReach),
               Guides = Measured(needs.RequestedGuides, held, static role => new Picture.Guide(role), loaded ? size : source, meters)
                   .Map((role, plane) => Windowed(plane, source, size, Sampled(role), window, loaded)),
           }, static (context, samples) => context with { Samples = samples })
           from entered in IO.lift(Position.Fold(Fin.Succ(started), static (held, position) => held.Bind(context => position.Entered(context))))
           from sequence in needs.Shot ? Shot : IO.pure(Option<FrameSequence>.None)
           from shot in sequence.Traverse(frames => FrameArchive.Shot(frames, window.IsSome ? source : size, (frame, asked) => Saved(frame, asked, entered, source, needs, window, meters))).As()
           from surveyed in IO.lift(overview.Traverse(whole => Overviewed(whole, entered with { Shot = shot, Subject = foreground.Map(Picture.Of) }, view, source, needs, meters)).As())
           select entered with { Shot = shot, Overview = surveyed };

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
               select (Placed(clean.Flatten().IfNone(light), Sampling.Lanczos), context with {
                   Extent = size,
                   Window = part.Bind(_ => context.Window),
                   Camera = camera,
                   PreviousCamera = previous,
                   Owners = RenderOwnerId.Unique(frame.Owners).Filter((owner, _) => needs.Owners.Exists(wanted => wanted == owner)),
                   Subject = context.Subject.Map(_ => Windowed(new Picture.Filtered(frame.Subject, new ImageFilter.Scale(whole, Sampling.Linear)), whole, size, Sampling.Linear, part)),
                   Guides = Measured(needs.RequestedGuides, held, Plane, read, meters).Map((role, plane) => Placed(plane, Sampled(role))),
               });

        Picture Plane(PlaneRole role) => RenderGuide.For(role).Map(guide => frame.Deferred(guide.Channel, new PixelContent.Values(), near)).IfNone(new Picture.Guide(role));

        Picture Placed(Picture picture, Sampling sampling) => near.IsSome ? picture : Windowed(Scaled(picture, frame.Extent, whole, sampling), whole, size, sampling, part);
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
        Rectangle covered = Rectangle.FromLTRB((int)double.Round(part.Left * across), (int)double.Round(part.Top * down), (int)double.Round(part.Right * across), (int)double.Round(part.Bottom * down));
        return PixelExtent.Validated(covered.Width, covered.Height).Map(size => Cut(new Picture.Filtered(Cut(whole, part), new ImageFilter.Scale(size, Sampling.Linear)), window with { X = window.X - covered.X, Y = window.Y - covered.Y }));
    }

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
    public IO<(Seq<PixelStream> Pictures, T Value)> Streams<T>(RenderedView view, Func<EffectGraph, Fin<(Seq<(Picture Pass, ColorEncoding Encoding)> Pictures, T Value)>> choose)
        => from size in view.Frame.Size
           let run = Over(view)
           let window = view.Window.IfNone(new Rectangle(System.Drawing.Point.Empty, size))
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from output in IO.lift(PixelExtent.Validated(window.Width, window.Height))
           from renderer in Drawing
           let fits = Fits(renderer, extent)
           from streams in fits && 4L * window.Width * window.Height >= (long)size.Width * size.Height
               ? run.Whole(renderer, view.Frame, Conversions.Present(window.Size != size, window), output, choose)
               : run.Windows(renderer, view.Frame, extent, window, choose)
                   | @catch(error => fits && error.Only(RhinoReason.Unsupported), _ => run.Whole(renderer, view.Frame, Some(window), output, choose))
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
               None: () => IO.lift(Imaging.Files.ImageFile.Of(picture, path.To(), depth)))
           let stated = metadata.IfNone(() => FileMetadata.Empty with { Density = PrintWidth.Map(width => picture.Extent.Width / width.Inches) })
           from saved in file.Save(path.To(), drawn.Value.Encoding.Transfer is Transfer.Pq or Transfer.Hlg ? stated with { Mastered = stated.Mastered | Some(drawn.Value.Display) } : stated)
           select saved;

    private IO<Imaging.Files.ImageFile> Layered(FilePath path, OutputDepth depth, ChannelNaming naming, PixelStream picture, ColorEncoding encoding, Seq<FrameLayer> beside) {
        ExrLayer<PixelStream> grade = naming.Beauty(picture, alpha: true);
        Option<ImageFormat> format = ImageFormat.Of(path.To());
        return format == Some(ImageFormat.Exr)
                ? IO.pure<Imaging.Files.ImageFile>(new Imaging.Files.ImageFile.Exr(grade.Cons(beside.Map(static layer => layer.Layer)).Strict(), depth, ExrCompression.Zip, Multipart: true))
            : format == Some(ImageFormat.Tiff)
                ? from renderer in Drawing
                  from file in Imaging.Files.ImageFile.Document.From(depth, beside.Map(layer => Raster(layer.Layer.Name, layer.Converted(encoding), visible: false))
                      .Add(Raster(grade.Name, picture, visible: true)).Strict(), (pass, extent) => renderer.Rendered(pass, extent))
                  select (Imaging.Files.ImageFile)file
            : IO.fail<Imaging.Files.ImageFile>(Fault.Of(RhinoReason.Unsupported, path));

        static DocumentLayer Raster(Option<string> name, PixelStream pixels, bool visible) => new DocumentLayer.Raster(name.IfNone(""), pixels, BlendingMode.Normal, 1f, visible);
    }

    private IO<(Seq<PixelStream> Pictures, T Value)> Whole<T>(MetalRenderer renderer, IRenderedFrame frame, Option<Rectangle> part, PixelExtent output,
        Func<EffectGraph, Fin<(Seq<(Picture Pass, ColorEncoding Encoding)> Pictures, T Value)>> choose)
        => from prepared in Prepared(frame)
           from chosen in IO.lift(choose(prepared.Graph))
           from drawn in chosen.Pictures.MapM(picture => Drawn(renderer, part.Fold(picture.Pass, Cut), picture.Encoding, prepared.Pixels, output))
           select (drawn.Map<PixelStream>(static picture => picture), chosen.Value);

    [Description("Refuses a frame too large to draw at once when an effect needs all of it, and names it")]
    public IO<Unit> Drawable(PixelExtent extent)
        => from chain in IO.lift(Planned)
           from renderer in Drawing
           from run in IO.lift(Chained)
           from reached in unless(Fits(renderer, extent), run.Reached(renderer, extent, Wanted(chain)).Map(static _ => unit)).As()
           select unit;

    private static bool Fits(MetalRenderer renderer, PixelExtent extent)
        => (long)extent.Width * extent.Height <= DrawnPixels && extent.Width <= renderer.Largest.Width && extent.Height <= renderer.Largest.Height;

    private IO<(EffectGraph Graph, EffectReach Reach, Func<Rectangle, Seq<Rectangle>> Cells)> Reached(MetalRenderer renderer, PixelExtent extent, Seq<RenderGuide> held)
        => from ready in Stack.Effects.Exists(static effect => effect is Effect<Denoise> { Runs: true })
               ? IO.lift(renderer.DenoiserReach(GuidePrefilter.None).Map(static _ => unit).MapFail(static error => Fault.Of(RhinoReason.Unsupported, nameof(Denoise), inner: error))) : unitIO
           let run = this with { Reaching = Some<Func<GuidePrefilter, Fin<EffectReach>>>(renderer.DenoiserReach) }
           from chain in IO.lift(run.Planned)
           from graph in run.Graph(chain, extent, extent, held.Map(static guide => guide.Plane), IO.lift(PixelFrame.Row([Vector4.One], new PixelContent.Values())))
           from reach in graph.Reach.Match(Some: IO.pure, None: () => IO.fail<EffectReach>(Fault.Of(RhinoReason.Unsupported, graph.Unbounded.Map(static effect => effect.Kind.Key).Distinct().Strict())))
           from cells in IO.lift(Cells(renderer.Largest, reach))
           select (graph, reach, cells);

    private static Picture Cut(Picture pass, Rectangle part) => new Picture.Filtered(pass, new ImageFilter.Crop(part));

    private static IO<PixelFrame> Drawn(MetalRenderer renderer, Picture pass, ColorEncoding encoding, FramePixels pixels, PixelExtent size)
        => renderer.Rendered(pass, pixels with { Extent = size }).Map(frame => frame.As(frame.Content.Encoded(Some(encoding))));

    private IO<(Seq<PixelStream> Pictures, T Value)> Windows<T>(MetalRenderer renderer, IRenderedFrame given, PixelExtent extent, Rectangle window,
        Func<EffectGraph, Fin<(Seq<(Picture Pass, ColorEncoding Encoding)> Pictures, T Value)>> choose)
        => from planned in IO.lift(Planned)
           from frame in IO.lift(() => given.Source)
           from channels in frame.Channels
           let held = Wanted(planned).Filter(guide => channels.Holds(guide.Channel)).Strict()
           from run in IO.lift((this with { Working = frame.Working.IfNone(Working), OwnerIds = frame.Owners.Map(RenderOwnerId.Unique) || OwnerIds }).Chained)
           from reached in run.Reached(renderer, extent, held)
           from chosen in IO.lift(choose(reached.Graph))
           from settled in run.Stack.Settled(renderer, before => before.Runs
               ? (run with { Stack = before }).Windows(renderer, given, extent, new Rectangle(0, 0, extent.Width, extent.Height), static graph => Fin.Succ((Seq((graph.Root, graph.Context.Encoding)), unit)))
                   .Map(static drawn => drawn.Pictures[0])
               : frame.Stream(RenderChannel.Rgba, FrameImaging.Light(run.Working)))
           let stated = run with { Stack = settled }
           from chain in IO.lift(stated.Planned)
           from size in IO.lift(EffectContext.OverviewOf(extent))
           let plan = new WindowPlan(stated, chain, renderer, frame, extent, held, reached.Reach, reached.Cells, FrameOverview.Of(frame, size, run.Working, held))
           let latest = Atom(Option<(Rectangle Part, Seq<PixelFrame> Frames)>.None)
           let ahead = int.Max(1, (int)long.Min(2L * reached.Reach.Pixels, HeldBytes / (16L * window.Width * int.Max(1, chosen.Pictures.Count))))
           from pictures in IO.lift(chosen.Pictures.Map((picture, index) => new PixelStream(extent, window, Cut(picture.Pass, window).Content.Encoded(Some(picture.Encoding)), region =>
               from drawn in latest.ValueIO
               from found in drawn.Filter(row => row.Part.Contains(region)).Match(
                   Some: static row => IO.pure(row.Frames),
                   None: () => {
                       Rectangle part = region with { Height = int.Clamp(ahead, region.Height, window.Bottom - region.Y) };
                       return plan.Drawn(part, graph => choose(graph).Map(static held => held.Pictures)).Bind(frames => latest.SwapIO(_ => Some((part, frames))).Map(_ => frames));
                   })
               select found[index]).Rebased()).Traverse(identity).As())
           select (pictures.Strict(), chosen.Value);

    [Description("A frame drawn a part at a time, in windows that overlap by as far as the effects read")]
    private sealed record WindowPlan(StackRun Run, EffectChain Chain, MetalRenderer Renderer, IRenderedFrame Frame, PixelExtent Extent, Seq<RenderGuide> Held, EffectReach Reach,
        Func<Rectangle, Seq<Rectangle>> Cells, FrameOverview Overview) {
        internal IO<Seq<PixelFrame>> Drawn(Rectangle part, Func<EffectGraph, Fin<Seq<(Picture Pass, ColorEncoding Encoding)>>> choose)
            => from size in IO.lift(PixelExtent.Validated(part.Width, part.Height))
               from rows in Cells(part).MapM(cell => Drawn(cell, Widened(cell, Reach, Extent), choose).Map(frames => (Cell: cell, Frames: frames)))
               select rows.Head.Map(static row => row.Frames).IfNone([]).Map((first, index) => new PixelFrame(part.Location, size, Extent, first.Content, block => rows.Iter(row =>
                   row.Frames[index].View.Span.CopyTo(MemoryMarshal.Cast<float, Vector4>(block).AsSpan2D(size.Height, size.Width)
                       .Slice(row.Cell.Y - part.Y, row.Cell.X - part.X, row.Cell.Height, row.Cell.Width))))).Strict();

        private IO<Seq<PixelFrame>> Drawn(Rectangle cell, Rectangle window, Func<EffectGraph, Fin<Seq<(Picture Pass, ColorEncoding Encoding)>>> choose)
            => from size in IO.lift(PixelExtent.Validated(window.Width, window.Height))
               from shown in IO.lift(PixelExtent.Validated(cell.Width, cell.Height))
               from light in Frame.Plane(RenderChannel.Rgba, FrameImaging.Light(Run.Working), window)
               from guides in Held.MapM(guide => Frame.Plane(guide.Channel, new PixelContent.Values(), window).Map(plane => (guide.Plane, plane.Rebased())))
               let roles = Held.Map(static guide => guide.Plane).Strict()
               from graph in Run.Graph(Chain, Extent, size, roles, Overview.Subject, window: Some(window), loaded: true, overview: Some(Overview))
               from pictures in IO.lift(choose(graph))
               from frames in pictures.MapM(picture => StackRun.Drawn(Renderer, Cut(picture.Pass, cell with { X = cell.X - window.X, Y = cell.Y - window.Y }), picture.Encoding,
                   new FramePixels(size) { Frame = light.Rebased(), Guides = toHashMap(guides) }, shown))
               select frames;
    }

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
}

[Description("All of a frame at a small size, read a strip at a time once an effect asks for it, and then kept")]
internal sealed record FrameOverview(PixelExtent Extent, Picture Light, IO<PixelFrame> Subject, HashMap<PlaneRole, Picture> Guides) {
    internal static FrameOverview Of(IRenderedFrame frame, PixelExtent size, Gamut working, Seq<RenderGuide> guides) {
        byte[] key = Guid.NewGuid().ToByteArray();
        IO<PixelFrame> light = Read(RenderChannel.Rgba, FrameImaging.Light(working), Sampling.Linear);
        return new(size, Plane(RenderChannel.Rgba, FrameImaging.Light(working), light), light.Bind(static pixels => ForegroundMask.Read(pixels)),
            toHashMap(guides.Map(guide => (guide.Plane, Plane(guide.Channel, new PixelContent.Values(), Read(guide.Channel, new PixelContent.Values(), StackRun.Sampled(guide.Plane)))))));

        Picture Plane(RenderChannel.Standard channel, PixelContent content, IO<PixelFrame> read)
            => new Picture.Image(new ImageSource.Deferred(new XxHash128().Bytes(key).Text(channel.Channel.ToString()).GetCurrentHashAsUInt128(), content, read.Map(static pixels => (PixelStream)pixels)));

        IO<PixelFrame> Read(RenderChannel.Standard channel, PixelContent content, Sampling sampling) {
            Atom<Option<PixelFrame>> held = Atom(Option<PixelFrame>.None);
            return held.ValueIO.Bind(known => known.Match(
                Some: IO.pure,
                None: () => from all in frame.Stream(channel, content)
                            from smaller in IO.lift(all.Reduced(size, averaged: sampling == Sampling.Linear))
                            from read in smaller.Cut()
                            from kept in held.SwapIO(_ => Some(read))
                            select read));
        }
    }
}
