using Darkroom.Interface.Views;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Darkroom.Interface.Grading;
using Darkroom.Looks;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Details;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Plotting;
using Rhino.Display;
using Rhino;
using UnitsNet;
using Wacton.Unicolour;

namespace Darkroom.Interface.Picture;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed class LevelsReading(
    PixelExtent proxyExtent, Seq<ReadOnlyMemory<uint>> histograms, ReadOnlyMemory<uint> formedHistogram, Option<(Fraction Shadows, Fraction Highlights)> clipping,
    Seq<(UnitPoint At, int Stops)> stopLabels, Option<(ScopeKind Kind, Rasm.Imaging.Pixels.Scope Specification, Seq<Figure.Field> Fields)> scopePlot, Option<MeasuredValue.ScopeCells> scopeCells) {
    private static readonly Samples s_empty = new(ReadOnlyMemory<float>.Empty);
    private readonly Samples _formed = Plot(formedHistogram);

    public static float DisplayWhite { get; } = -float.Log2(Metering.MiddleGray);
    public PixelExtent ProxyExtent { get; } = proxyExtent;
    public Seq<Samples> PictureHistogram { get; } = histograms.Map(Plot).Strict();
    public Option<(Fraction Shadows, Fraction Highlights)> Clipping { get; } = clipping;
    public Seq<(UnitPoint At, int Stops)> StopLabels { get; } = stopLabels;
    public Option<(ScopeKind Kind, Rasm.Imaging.Pixels.Scope Specification, Seq<Figure.Field> Fields)> ScopePlot { get; } = scopePlot;
    public Option<MeasuredValue.ScopeCells> ScopeCells { get; } = scopeCells;

    public (Samples Picture, Samples Formed) Luma => (PictureHistogram.Last.IfNone(s_empty), _formed);

    public Option<(uint Count, double Share, double Darker)> Count(int bin, Option<int> channel, bool formed)
        => (formed ? Some(formedHistogram) : channel.Match(Some: index => histograms.At(index), None: () => histograms.Last))
            .Filter(values => bin >= 0 && bin < values.Length).Bind(values => {
                ulong total = MemoryMarshal.ToEnumerable(values).Aggregate(0UL, static (count, value) => count + value);
                ulong darker = MemoryMarshal.ToEnumerable(values[..bin]).Aggregate(0UL, static (count, value) => count + value);
                uint count = values.Span[bin];
                return Conversions.Present(total > 0UL, (count, (double)count / total, (double)darker / total));
            });

    private static Samples Plot(ReadOnlyMemory<uint> counts)
        => new(MemoryMarshal.ToEnumerable(counts[..int.Min(counts.Length, ScopeKind.VisibleBins)]).Select(static count => (float)count).ToArray());
}

internal sealed record KeptCamera(KeptGeneration Source, CameraView Camera);

internal sealed record PictureReading(Option<GradedFrame> Frame) {
    public Guid SourceId { get; init; }
    public long Revision { get; init; }
    internal Option<KeptGeneration> Kept { get; init; }
    public Option<GradedFrame> Previous { get; init; }
    public Gamut Working { get; init; } = Gamut.StandardRgb;
    public Option<CameraView> LiveCamera { get; init; }
    internal Option<(string Name, float Left, float Width)> LiveRegion { get; init; }
    public Option<string> LiveCameraName => LiveRegion.Map(static region => region.Name).Filter(static name => !string.IsNullOrWhiteSpace(name));
    internal Option<ViewportStyleChoice> LiveStyle { get; init; }
    public Option<Guid> LiveViewport { get; init; }
    public Option<DocumentStamp> SceneStamp { get; init; }
    internal (long Model, long Cameras) PlanRevision { get; init; }
    internal HashMap<Guid, long> PlanPorts { get; init; }
    public Option<Tolerances> Tolerance { get; init; }
    public HashMap<Guid, KeptCamera> Prints { get; init; }
    public Option<float> HighlightStops { get; init; }
    public Option<Angle> Accent { get; init; }
    public HashMap<Guid, MeasuredValue.Reach> Reaches { get; init; }
    public Option<LevelsReading> Levels { get; init; }
    internal bool LevelsPending { get; init; }
    public Option<ToneField.Grid> Tones { get; init; }
    public DocumentChanges Changes { get; init; } = DocumentChanges.Empty;
    public Option<(Guid Id, RenderSessionState State)> Stopped { get; init; }
    public Option<(Guid Id, RenderSessionState State)> Active { get; init; }
    public Seq<Effect> LutOmitted { get; init; }
    private HashMap<Key, Transform> Sheets { get; init; }

    internal Option<GradedFrame> RegisteredPrevious
        => from previous in Previous
           from frame in Frame
           from tolerances in Tolerance
           let prior = previous.Camera
           let now = frame.Camera
           where (long)prior.Pixels.Width * now.Pixels.Height == (long)prior.Pixels.Height * now.Pixels.Width && now.Matches(prior, tolerances)
           select previous;

    public bool Walking(Tolerances tolerances) => Frame.Exists(frame => LiveCamera.Exists(live => !live.Pose.Matches(frame.Camera.Pose, tolerances)));

    public IO<Unit> Approach(RhinoDoc doc)
        => IO.lift(Frame.ToFin(Fault.Of(RhinoReason.Missing, nameof(Frame))))
            .Bind(frame => IO.lift(() => ignore(Session.StartAsync(ViewRows.Stand(doc, frame.Camera).Bracket(), nameof(Approach)))));

    public Option<FrameSample> Sample(UnitPoint at) => Frame.Bind(frame => frame.At(at));

    public Option<UnitPoint> SpotFor(Guid effectId, UnitPoint fallback)
        => Frame.Map(_ => Reaches.Find(effectId).Filter(static reach => reach.Peak > 0f).Map(static reach => reach.Place).IfNone(fallback));

    public Option<UnitPoint> Projected(Spot spot)
        => Sheets.Find(spot.Region)
            .Map(sheet => sheet * new Point3d(spot.Share.X, spot.Share.Y, 0d))
            .Bind(Within);

    internal Option<UnitPoint> Projected(Key region, UnitPoint spot)
        => Sheets.Find(region).Bind(sheet => sheet.TryGetInverse(out Transform forward)
            ? Within(forward * new Point3d(spot.X, spot.Y, 0d))
            : None);

    private static Option<UnitPoint> Within(Point3d point)
        => (Fraction.Validated((float)point.X), Fraction.Validated((float)point.Y))
            .Apply(static (across, down) => new UnitPoint(across, down)).As().ToOption();

    // --- [SOURCES]

    private static readonly ConditionalWeakTable<RhinoDoc, StateReading<PictureReading>> s_readings = [];

    public static StateReading<PictureReading> Of(RhinoDoc doc, StateSource<DarkroomView> view)
        => s_readings.GetValue(doc, target => Reading(target, view, PictureCache.Of(target)));

    private static StateReading<PictureReading> Reading(RhinoDoc doc, StateSource<DarkroomView> view, PictureCache cache) {
        StateSource<EffectChain> stacks = StackEffect.Of<DarkroomEffect>(doc);
        StateReading<Option<(Guid Viewport, CameraView Camera)>> live = CameraSource.Live(doc, new ViewportTarget.Active());
        Ref<Option<Owned<Exposure>>> slot = Ref(Option<Owned<Exposure>>.None);
        Ref<Option<Owned<(KeptGeneration Kept, Option<GradedFrame> Frame)>>> comparison =
            Ref(Option<Owned<(KeptGeneration, Option<GradedFrame>)>>.None);
        Ref<Option<Owned<DocumentMark>>> scene = Ref(Option<Owned<DocumentMark>>.None);
        Atom<long> revisions = Atom(0L);
        Atom<(long Model, long Cameras)> plan = Atom((Model: 0L, Cameras: 0L));
        Atom<HashMap<Guid, long>> ports = Atom(HashMap<Guid, long>());
        Atom<long> styleVersion = Atom(0L);
        Atom<Option<(Guid Viewport, long Version, ViewportStyleChoice Mode)>> style = Atom(Option<(Guid Viewport, long Version, ViewportStyleChoice Mode)>.None);
        HostEvent<Unit> styles = (DisplayModes.Switches.In(doc).Signal() + DisplayModes.Changed.Signal()).PerTurn()
            .Choose(_ => Some(styleVersion.Swap(static version => version + 1))).Signal();
        HostEvent<Unit> model = (DocumentEvents.ModelChanged(doc) + DocumentEvents.PropertiesChanged.In(doc).Signal()).PerTurn()
            .Choose(_ => Some(plan.Swap(static revision => (revision.Model + 1, revision.Cameras)))).Signal();
        HostEvent<Unit> cameras = NamedStates.Catalog([NamedViews.Table, Snapshots.Table]).Marks
            .Choose(serial => Conversions.Present(serial == doc.RuntimeSerialNumber, unit)).PerTurn()
            .Choose(_ => Some(plan.Swap(static revision => (revision.Model, revision.Cameras + 1)))).Signal();
        HostEvent<Unit> projections = Viewports.ProjectionChanged.In(doc).Choose(static args => Some(args.Viewport.Id)).PerTurn()
            .Choose(ids => Some(ports.Swap(revisions => ids.Distinct().Fold(revisions,
                static (all, id) => all.AddOrUpdate(id, all.Find(id).IfNone(0L) + 1))))).Signal();
        IO<long> changed = revisions.SwapIO(static value => value + 1);
        Conduit<Unit, Unit> arrived = Conduit.make(Buffer<Unit>.Newest(1));

        IO<Exposure> Open(Guid id, Option<KeptGeneration> kept,
            Func<DocumentMark, IO<Option<GradedFrame>>> frame, Option<RenderSession> session = default, bool final = false)
            => Scopes.Replace(slot,
                from mark in DocumentEvents.Since(doc)
                from current in Scopes.Acquired(frame(mark))
                from rebased in current.Bind(static graded => graded.Stamp).Traverse(mark.Rebase).As()
                from revision in changed
                let exposure = new Exposure(id, kept, current, mark, session.Map(static found => found.Id), final)
                from edited in mark.Changed.Within(_ => arrived.Post(unit))
                from observed in session.Traverse(found => found.Events.Of<RenderWindowEvent.SessionStateChanged>()
                    .Within(_ => arrived.Post(unit), Delivery.Posted)).As()
                from watched in current.Traverse(graded => Scopes.Forked(graded.Changed.ReduceIO(unit, (_, _) =>
                    changed.Bind(_ => arrived.Post(unit)).Map(static _ => Reduced.Continue(unit))))).As()
                from measured in current.Traverse(graded => Scopes.Forked(exposure.Measure(graded, arrived.Post(unit)))).As()
                select exposure).Scoped(Some(cache.Lifetime));

        IO<Option<GradedFrame>> OpenLive(DocumentMark mark, RenderSession session, EffectChain stack, bool final, bool completed)
            => from source in IO.lift(() => session.Document.IfNone(doc)).OnMainThread
               from stamp in source.Equals(doc) ? mark.Stamp : DocumentEvents.Stamp(source)
               from run in DarkroomEffect.Definition.Run(Some(source), stack)
               from camera in session.Camera
               from opened in GradedFrame.Open(run with { Rendering = !final, SourceDenoise = completed ? run.SourceDenoise : None },
                   session, camera, Some(stamp))
               select Some(opened);

        IO<Option<T>> Held<TKey, T>(Ref<Option<Owned<T>>> resource, Option<TKey> requested, Func<T, TKey, bool> matches, Func<TKey, IO<T>> acquire)
            where TKey : notnull
            => requested.Match(
                Some: key => atomicIO(() => resource.Value.Map(static owned => owned.Value))
                    .Bind(prior => prior.Filter(value => matches(value, key)).Map(IO.pure)
                        .IfNone(() => Scopes.Replace(resource, acquire(key)).Scoped(Some(cache.Lifetime)))).Map(Some),
                None: () => Scopes.Clear(resource).Map(static _ => Option<T>.None));

        IO<Option<GradedFrame>> Compared(Option<KeptGeneration> previous)
            => Held(comparison, previous, static (prior, kept) => prior.Kept == kept, kept =>
                Scopes.Acquired(KeptFrames.Find(doc, kept, KeptSize.Picture)).Map(frame => (Kept: kept, Frame: frame)))
                .Map(static found => found.Bind(static prior => prior.Frame));

        IO<DocumentMark> watchScene =
            from opened in Scopes.Acquired(DocumentEvents.Since(doc))
            from watched in opened.Stamped.Within(_ => arrived.Post(unit))
            from styled in ViewportComparison.Watch(doc, view)
            select opened;

        IO<PictureReading> read =
            from shown in view.Read.Map(static views => views.Head.IfNone(static () => new DarkroomView()))
            from stack in stacks.Read.Map(static read => read.Head.IfNone(EffectChain.Empty))
            let displayed = shown.ViewportComparison.IsSome ? stack : shown.DisplayGrade(stack)
            from held in atomicIO(() => slot.Value.Map(static owned => owned.Value))
            from local in QueueRun.Capture(doc).Bind(found => found.IsSome ? IO.pure(found) : RenderSession.Latest(new Renderer.Current(), Some(doc)))
            from session in local.Map(static found => IO.pure(Some(found))).IfNone(() =>
                held.Bind(static picture => picture.SessionId).Traverse(RenderSession.Find).As().Map(static found => found.Flatten()))
            from state in session.Traverse(static found => found.State.Map(status => (found.Id, State: status))).As()
            let stopped = state.Filter(static item => item.State.Valuable
                && (item.State.Canceled || item.State.Status is RenderStatus.Canceled or RenderStatus.Aborted or RenderStatus.Failed))
            let completed = state.Exists(static item => item.State.Status is RenderStatus.Completed)
            let final = stopped.IsSome || completed
            let inProgress = state.Exists(static item => item.State.Status is RenderStatus.Rendering or RenderStatus.Paused)
                || stopped.Exists(item => shown.DismissedStop != Some(item.Id) && held.Exists(opened => opened.Id == item.Id))
            let browsing = shown.Entry.Filter(_ => !inProgress)
            from saved in browsing.Traverse(entry => {
                IO<(Option<KeptGeneration> Current, Option<KeptGeneration> Previous)> empty = IO.pure(
                    (Current: Option<KeptGeneration>.None, Previous: Option<KeptGeneration>.None));
                return shown.PinnedPrints.Values.Take(1).Any(kept => kept.Entry == entry)
                    ? shown.PinnedPrints.Find(shown.Moment).Match(
                        Some: kept => KeptFrames.Pair(entry, shown.Moment, Some(kept)),
                        None: () => empty)
                    : RenderQueue.Contains(doc, entry).Bind(present => present ? KeptFrames.Pair(entry, shown.Moment) : empty);
            }).As()
            from selected in saved.Match(
                Some: pair => pair.Current.Match(
                    Some: kept => held.Filter(prior => prior.Kept == Some(kept))
                        .Map(static value => IO.pure(value)).IfNone(() => Open(kept.Entry, Some(kept),
                            _ => KeptFrames.Find(doc, kept, KeptSize.Picture))).Map(Some),
                    None: () => Scopes.Clear(slot).Map(static _ => Option<Exposure>.None)),
                None: () => session.Filter(found => shown.DismissedStop != Some(found.Id)
                        && state.Exists(static item => item.State.Valuable || item.State.Status is RenderStatus.Rendering or RenderStatus.Completed))
                    .Match(Some: found => held.Filter(prior => prior.SessionId == Some(found.Id) && prior.Final == final)
                        .Map(static value => IO.pure(value)).IfNone(() => Open(found.Id, None,
                            mark => OpenLive(mark, found, stack, final, completed), Some(found), final)).Map(Some),
                        None: () => IO.pure(held.Filter(static prior => prior.SessionId.IsSome))))
            from previous in Compared(saved.Filter(_ => shown.Held<PictureTool.Compare>().IsSome).Bind(static pair => pair.Previous))
            from revision in revisions.ValueIO
            from picture in selected.Traverse(exposure => exposure.Read(revision, stack, displayed, shown.Held<PictureTool.Stops>().Map(_ => shown.Scope))).As()
            from sceneMark in Held(scene, Conversions.Present(shown.ViewportComparison.IsSome || shown.ComparedModel.IsSome, unit),
                static (_, _) => true, _ => watchScene)
            from stamp in sceneMark.Traverse(static mark => mark.Stamp).As()
            from tolerances in Tolerances.Read(doc)
            from active in live.Read
            let version = styleVersion.Value
            from liveStyle in active.Traverse(current => style.Value.Filter(rating => rating.Viewport == current.Viewport && rating.Version == version)
                .Map(rating => IO.pure(Some(rating.Mode))).IfNone(() => ViewportComparison.CurrentOf(doc, new ViewportTarget.Id(current.Viewport))
                    .Bind(found => style.SwapIO(_ => Some((current.Viewport, version, found.Mode))).Map(_ => Some(found.Mode)))
                    | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), static _ => IO.pure(Option<ViewportStyleChoice>.None)))).As()
            let result = picture.IfNone(static () => new PictureReading(None))
            from projection in IO.lift(() => (
                Sheets: result.Frame.Map(graded => Sheeted(doc, graded.Camera.Sheet)).IfNone(HashMap<Key, Transform>()),
                Region: from current in active
                        from viewPort in Optional(doc.Views.ActiveView)
                        where viewPort.ActiveViewportID == current.Viewport
                        let local = viewPort.ActiveViewport
                        let bounds = local.Bounds
                        let width = (float)viewPort.MainViewport.Bounds.Width
                        where width > 0f && bounds.Width > 0
                        select (local.Name, local.Id == viewPort.MainViewport.Id ? 0f : bounds.Left / width, bounds.Width / width))).OnMainThread
            select result with {
                Sheets = projection.Sheets,
                Previous = previous,
                LiveCamera = active.Map(static current => current.Camera),
                LiveRegion = projection.Region,
                LiveStyle = liveStyle.Flatten(),
                LiveViewport = active.Map(static current => current.Viewport),
                SceneStamp = stamp,
                PlanRevision = plan.Value,
                PlanPorts = ports.Value,
                Tolerance = Some(tolerances),
                Active = state.Filter(static item => item.State.Status is RenderStatus.Waiting or RenderStatus.Initializing or RenderStatus.Rendering or RenderStatus.Paused),
                Stopped = stopped.Filter(item => item.Id == result.SourceId),
                Reaches = cache.Reaches(result.SourceId, result.Revision, stack),
            };
        HostEvent<Unit> renderChanged = RenderingEvent.Events.Of<RenderingEvent.Cloned>().Signal()
            + RenderingEvent.Events.Of<RenderingEvent.EngineStateChanged>().Signal() + RenderingEvent.Events.Of<RenderingEvent.Finished>().In(doc).Signal();
        return new StateReading<PictureReading>(cache.Read(read),
            Source.merge(view.Changed, stacks.Changed, cache.Changed, arrived.Source, live.Changed,
                model.Feed, cameras.Feed, projections.Feed, styles.Feed, KeptFrames.Changed.Signal().Feed, renderChanged.Feed,
                RenderJob.Changed.Feed, RenderQueue.Marks.Choose(serial => Conversions.Present(serial == doc.RuntimeSerialNumber, unit)).Feed));
    }

    private sealed class Exposure(Guid id, Option<KeptGeneration> kept, Option<GradedFrame> frame,
        DocumentMark mark, Option<Guid> session, bool final) {
        private sealed record Grade(long Revision, EffectChain Stack, Option<ScopeKind> Scope);

        public Guid Id => id;
        public Option<KeptGeneration> Kept => kept;
        public Option<Guid> SessionId => session;
        public bool Final => final;

        private readonly Atom<Option<(Grade Grade, PictureReading Picture)>> _grade = Atom(Option<(Grade, PictureReading)>.None);
        private readonly Conduit<Unit, Unit> _requests = Conduit.make(Buffer<Unit>.Newest(1));
        private readonly Ref<(Option<Grade> Requested, Option<(Grade Grade, Option<LevelsReading> Levels)> Measured)> _preview =
            Ref((Option<Grade>.None, Option<(Grade, Option<LevelsReading>)>.None));

        public IO<PictureReading> Read(long revision, EffectChain stack, EffectChain displayed, Option<ScopeKind> scope)
            => frame.Map(graded => Read(graded, new Grade(revision, stack, scope), displayed))
                .IfNone(static () => IO.pure(new PictureReading(None)));

        private IO<PictureReading> Read(GradedFrame frame, Grade grade, EffectChain displayed)
            => from edits in mark.Read
               from cached in _grade.ValueIO
               let reusable = cached.Filter(held => held.Grade.Revision == grade.Revision)
               from picture in reusable.Filter(held => held.Grade == grade).Map(static held => IO.pure(held.Picture))
                   .IfNone(() => frame.Proxy(RenderPicture.ProxySide, proxy =>
                       reusable.Map(static held => IO.pure(held.Picture)).IfNone(() => Plain(proxy, new PictureReading(Some(frame)) {
                           Working = frame.Working, SourceId = id, Revision = grade.Revision, Kept = kept,
                       })).Bind(plain => plain.Graded(proxy, grade.Stack, grade.Scope, includeTones: true)))
                       .Bind(measured => _grade.SwapIO(_ => Some((grade, measured))).Map(_ => measured)))
               from shown in Presented(picture, Conversions.Present(displayed != grade.Stack, grade with { Stack = displayed }))
               select shown with { Changes = edits };

        private IO<PictureReading> Presented(PictureReading picture, Option<Grade> requested)
            => from prior in _preview.Exchange(held => (requested, held.Measured))
               from posted in when(requested.IsSome && prior.Requested != requested, _requests.Post(unit)).As()
               from current in atomicIO(() => _preview.Value)
               select requested.Fold(picture, (visible, grade) => current.Measured.Match(
                   Some: found => found.Grade == grade ? visible with { Levels = found.Levels }
                       : visible with {
                           LevelsPending = true,
                           Levels = found.Grade.Revision == grade.Revision && found.Grade.Scope == grade.Scope
                               ? found.Levels || visible.Levels : visible.Levels,
                       },
                   None: () => visible with { LevelsPending = true }));

        public IO<Unit> Measure(GradedFrame frame, IO<Unit> arrived)
            => _requests.Source.ReduceIO(unit, (_, _) =>
                from current in atomicIO(() => _preview.Value)
                from measured in current.Requested.Filter(grade => current.Measured.ForAll(found => found.Grade != grade))
                    .Traverse(grade => Measured(frame, grade, arrived)).As()
                select Reduced.Continue(unit));

        private IO<Unit> Measured(GradedFrame frame, Grade requested, IO<Unit> arrived)
            => from cached in _grade.ValueIO
               from levels in cached.Filter(held => held.Grade.Revision == requested.Revision)
                   .Map(held => frame.Proxy(RenderPicture.ProxySide, proxy => held.Picture.Graded(proxy, requested.Stack, requested.Scope, includeTones: false))
                       .Map(static picture => picture.Levels)
                       | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.lift(() => Session.Failed(error))
                           .Map(static _ => Option<LevelsReading>.None)))
                   .IfNone(() => IO.pure(Option<LevelsReading>.None))
               from prior in _preview.Exchange(held => held.Requested == Some(requested) ? (held.Requested, Some((requested, levels))) : held)
               from posted in when(prior.Requested == Some(requested), arrived).As()
               select unit;
    }

    // --- [MEASUREMENTS]

    private static readonly PixelExtent s_grid = PixelExtent.Validated(108, 74).ThrowIfFail();
    private static readonly ColorEncoding s_linearDisplay = new(ColorEncoding.Srgb.Gamut, new Transfer.Linear());
    private static readonly float s_labelHeadroom = ScopeKind.Stops.High;

    private static readonly Fin<Rasm.Imaging.Pixels.Scope> s_histogram = ScopeKind.Histogram.Scoped(s_linearDisplay.Gamut);

    private static IO<PictureReading> Plain(GradedFrame proxy, PictureReading picture) {
        PixelPass.Frame frame = new();
        PixelPass.Measured levels = new(frame, new Measurement.Percentiles(0.01f, ScopeKind.HighlightQuantile, Some(picture.Working)));
        PixelPass signal = frame.Converted(new ColorEncoding(picture.Working, new Transfer.Linear()), ColorEncoding.Srgb);
        PixelPass.Measured colors = new(signal, new Measurement.ChromaticProfile(ColorEncoding.Srgb.Gamut, [
            new ChromaticBand(new UnitRect(UnitPoint.Start, UnitPoint.BottomTrailing), new ChromaticWeight.Powered(1f, 1f)),
        ]));
        return use(proxy.Run(EffectChain.Empty, proxy.Extent, [levels, colors]), static ran => ran.Picture.Dispose())
            .Map(ran => picture with {
                HighlightStops = ran.Measured.Find(levels).Bind(static result => result is MeasuredValue.Levels { High: > 0f and < float.PositiveInfinity } sample
                    ? Some(float.Log2(sample.High / Metering.MiddleGray)) : None),
                Accent = ran.Measured.Find(colors).Bind(static reading => reading is MeasuredValue.ChromaticProfile { MeanChroma: > 7f / byte.MaxValue } profile
                    ? profile.Bands.Head.Bind(Hue) : None),
            }).Bracket();
    }

    private static Option<Angle> Hue(Vector3 rgb) {
        float peak = float.Max(rgb.X, float.Max(rgb.Y, rgb.Z));
        return peak is > 0f and < float.PositiveInfinity
            ? Some(new Unicolour(ColourSpace.Rgb, float.Max(0f, rgb.X / peak), float.Max(0f, rgb.Y / peak), float.Max(0f, rgb.Z / peak)).Oklch.H)
                .Filter(double.IsFinite).Map(static hue => Angle.FromDegrees(hue))
            : None;
    }

    private IO<PictureReading> Graded(GradedFrame proxy, EffectChain stack, Option<ScopeKind> scope, bool includeTones) {
        Fin<(PixelPass Output, Seq<PixelPass.Measured> Readings, Func<HashMap<PixelPass.Measured, MeasuredValue>, PictureReading> Value)> Select(EffectGraph graph) {
            (PixelPass light, EffectContext sceneEncoding) = graph.LightStep;
            PixelPass picture = graph.Root.Converted(graph.Context.Encoding, ColorEncoding.Srgb);
            PixelPass linear = graph.Root.Converted(graph.Context.Encoding, s_linearDisplay);
            ColorEncoding sceneLinear = new(sceneEncoding.Working, new Transfer.Linear());
            PixelPass surface = light.Converted(sceneEncoding.Encoding, sceneLinear).Exposed(-s_labelHeadroom);
            Option<PixelPass.Measured> display = includeTones ? Some(new PixelPass.Measured(linear, new Measurement.Tones(s_grid, s_linearDisplay.Gamut, 0.12f, 0.88f))) : None;
            PixelPass.Measured scene = new(surface, new Measurement.Tones(s_grid, sceneLinear.Gamut, 0f, 1f));
            PixelPass.Measured clipping = new(linear, new Measurement.Clipping(new LevelRange(0f, 1f)));
            return from baseline in graph.AtStage(EffectStage.Formation)
                   from histogram in s_histogram
                   from plot in scope.Filter(static shown => shown != ScopeKind.Histogram).Traverse(static shown => shown.Scoped(s_linearDisplay.Gamut)).As()
                   let bars = new PixelPass.Measured(linear, new Measurement.Scope(histogram))
                   let reference = ReferenceEquals(baseline.Root, graph.Root) && baseline.Context.Encoding == graph.Context.Encoding
                       ? bars
                       : new PixelPass.Measured(baseline.Root.Converted(baseline.Context.Encoding, s_linearDisplay), new Measurement.Scope(histogram))
                   let field = plot.Map(kind => new PixelPass.Measured(kind switch {
                       Rasm.Imaging.Pixels.Scope.Histogram or Rasm.Imaging.Pixels.Scope.Chromaticity => linear,
                       Rasm.Imaging.Pixels.Scope.Waveform or Rasm.Imaging.Pixels.Scope.Vectorscope => picture,
                   }, new Measurement.Scope(kind)))
                   let cells = plot.Bind(specification => specification is Rasm.Imaging.Pixels.Scope.Grid grid
                       ? Some(new PixelPass.Measured(specification is Rasm.Imaging.Pixels.Scope.Chromaticity ? linear : picture, new Measurement.ScopeCells(grid))) : None)
                   let requests = display.ToSeq() + Seq(clipping, bars, reference).Distinct() + scope.Map(_ => scene).ToSeq() + field.ToSeq() + cells.ToSeq()
                   select (graph.Root, requests, new Func<HashMap<PixelPass.Measured, MeasuredValue>, PictureReading>(readings => {
                       Seq<ReadOnlyMemory<uint>> measured = Histograms(readings, bars);
                       ReadOnlyMemory<uint> formed = (ReferenceEquals(reference, bars) ? measured : Histograms(readings, reference)).Last.IfNone(default(ReadOnlyMemory<uint>));
                       Option<(Fraction Shadows, Fraction Highlights)> clipped =
                           from result in readings.Find(clipping)
                           from counts in result is MeasuredValue.Clipped { Eligible: > 0 } values ? Some(values) : None
                           select (Fraction.Clamped((float)counts.BelowAny / counts.Eligible), Fraction.Clamped((float)counts.AboveAny / counts.Eligible));
                       return this with {
                           LutOmitted = graph.Omitted.Strict(),
                           Tones = display.Bind(readings.Find).Bind(static result => result is MeasuredValue.Tones tones ? Some(tones.Grid) : Option<ToneField.Grid>.None),
                           Levels = Some(new LevelsReading(proxy.Extent, measured, formed, clipped,
                               readings.Find(scene).ToSeq().Bind(static result => result is MeasuredValue.Tones tones ? Labels(tones.Grid) : Seq<(UnitPoint, int)>()),
                               ScopePlot(readings, plot, field),
                               cells.Bind(readings.Find).Bind(static result => result is MeasuredValue.ScopeCells membership ? Some(membership) : None))),
                       };
                   }));
        }

        Option<(ScopeKind Kind, Rasm.Imaging.Pixels.Scope Specification, Seq<Figure.Field> Fields)> ScopePlot(HashMap<PixelPass.Measured, MeasuredValue> readings,
            Option<Rasm.Imaging.Pixels.Scope> plot, Option<PixelPass.Measured> field)
            => from kind in scope
               from specification in plot
               from measured in field.Bind(readings.Find)
               from fields in measured is MeasuredValue.Counts counts ? counts.Planes.Traverse(static plane =>
                   plane.TryGetMemory(out ReadOnlyMemory<float> values)
                       ? ToneScope.Density(plane.Width, plane.Height, values).ToOption() : None).As() : None
               select (kind, specification, fields);

        return use(IO.lift(RenderPicture.AvailableGrade(proxy, stack)).Bind(grade => proxy.Run(Select, grade, proxy.Extent)), static ran => ran.Picture.Dispose())
            .Map(static ran => ran.Value(ran.Measured)).Bracket();
    }

    private static Seq<ReadOnlyMemory<uint>> Histograms(HashMap<PixelPass.Measured, MeasuredValue> readings, PixelPass.Measured pass)
        => readings.Find(pass).Map(static result => result is MeasuredValue.Histogram counts ? counts.Planes : []).IfNone([]);

    private static Seq<(UnitPoint At, int Stops)> Labels(ToneField.Grid grid) {
        int low = int.CreateChecked(ScopeKind.Stops.Low) / ScopeKind.ContourInterval;
        int high = int.CreateChecked(ScopeKind.Stops.High) / ScopeKind.ContourInterval;
        Vector2 margin = new(1.5f / grid.Columns, 1.5f / grid.Rows);
        UnitRect area = new(UnitPoint.Clamped(margin), UnitPoint.Clamped(Vector2.One - margin));
        Seq<(int Stops, float Level, UnitPoint Near)> targets = toSeq(Enumerable.Range(low + 1, high - low - 1)).Map(static tick => {
            int stops = tick * ScopeKind.ContourInterval;
            float light = Metering.MiddleGray * float.Exp2(stops - s_labelHeadroom);
            return (stops, light, UnitPoint.Clamped(new Vector2(float.Lerp(0.12f, 0.88f, (stops - ScopeKind.Stops.Low) / ScopeKind.Stops.Span), 0.54f)));
        });
        return grid.Crossings(targets, area, static cell => cell.Lightest > 0f && float.IsFinite(cell.Darkest) && cell.Darkest <= cell.Lightest
            ? Some(float.Lerp(cell.Darkest, cell.Lightest, 0.5f)) : None).Map(static crossing => (crossing.At, crossing.Id)).Strict();
    }

    // --- [PROJECTION]

    private static HashMap<Key, Transform> Sheeted(RhinoDoc doc, Rectangle3d sheet)
        => toHashMap(toSeq(doc.Views.GetViewList(ViewTypeFilter.All)).Choose(view => view.ActiveViewport.ToSheet(sheet)
            .Map(xform => ((Key)new Key.Ordinal(view.RuntimeSerialNumber), xform))));
}
