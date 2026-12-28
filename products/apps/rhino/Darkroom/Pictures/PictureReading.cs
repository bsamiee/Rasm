using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Threading.Channels;
using Darkroom.Grading;
using Darkroom.Queue;
using Darkroom.Styles;
using Rasm.Diagnostics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets.Callouts;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.Display;
using UnitsNet;
using Wacton.Unicolour;

namespace Darkroom.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record PictureReading(Option<GradedFrame> Frame) {
    private sealed record Subject(Guid Id, Option<KeptGeneration> Kept, Option<Guid> Session, bool Final);

    [Description("What the tones of a picture are measured of: the light of a revision, through the chain of the document and the one that shows")]
    private sealed record Grade(long Revision, EffectChain Stack, EffectChain Shown, bool Stops, Option<VideoScope> Plot);

    [Description("What was asked for last, worked out beside the reads that ask. They go on with the last answer, which is let go once the next has arrived. A question that is replaced has a moment to end, so answers keep coming while a slider is dragged, and is given up after it. After a failure the next read asks again")]
    private sealed class Answers<TKey, T>(EnvIO lifetime, IO<Unit> arrived) where TKey : notnull {
        private sealed record Question(TKey Key) {
            internal CancellationTokenSource Ends { get; } = new();
        }

        private readonly Channel<Unit> _turn = Channel.CreateBounded<Unit>(1);
        private readonly Atom<Option<Question>> _asked = Atom(Option<Question>.None);
        private readonly Ref<Option<Owned<(TKey Key, T Value)>>> _held = Ref(Option<Owned<(TKey, T)>>.None);

        internal IO<Option<(TKey Key, T Value)>> Held => atomicIO(() => _held.Value.Map(static owned => owned.Value));

        internal IO<Option<(TKey Key, T Value)>> Read(TKey key, Func<Option<(TKey Key, T Value)>, IO<T>> answer)
            => from asked in _asked.ValueIO
               from started in when(asked.Map(static last => last.Key) != Some(key), IO.lift(() => {
                   Question next = new(key);
                   ignore(_asked.Swap(_ => Some(next)));
                   asked.Iter(static prior => prior.Ends.CancelAfter(s_grace));
                   return ignore(Session.StartAsync(Answered(next, answer), nameof(PictureReading)));
               })).As()
               from held in Held
               select held;

        private IO<Unit> Answered(Question question, Func<Option<(TKey Key, T Value)>, IO<T>> answer)
            => (from linked in use(() => CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token, question.Ends.Token))
                from scope in use(() => EnvIO.New(lifetime.Resources, linked.Token))
                from done in PictureCache.Serialized(_turn, _asked.ValueIO.Bind(last => when(last == Some(question), Held.Bind(held =>
                    Scopes.Replace(_held, answer(held).Map(value => (question.Key, value)))) >> arrived).As())).Scoped(Some(scope))
                select done).Bracket()
                | @catch(static error => error.IsCancellation, static _ => unitIO)
                | @catch(static _ => true, error => IO.lift(() => Session.Failed(error)) >> _asked.SwapIO(held => held.Filter(last => last != question)).Map(unit));
    }

    [Description("What is on its way to the reads of a document: answers that arrived, and the grade a viewport drew since the last read, which runs ahead of the stored one while a slider is dragged")]
    private sealed class Arrivals {
        internal Conduit<Unit, Unit> Posts { get; } = Conduit.make(Buffer<Unit>.Newest(1));
        private readonly Ref<(EffectChain Stored, EffectChain Drawn)> _grades = Ref((EffectChain.Empty, EffectChain.Empty));

        internal IO<EffectChain> Shown(EffectChain stored) => atomicIO(() => _grades.Swap(held => held.Stored == stored ? held : (stored, stored)).Drawn);

        internal IO<Unit> Drew(EffectChain stack)
            => _grades.Exchange(held => (held.Stored, stack)).Bind(prior => when(prior.Drawn != stack, Posts.Post(unit)).As());
    }

    private sealed class Exposure(PictureReading opened, DocumentMark mark, Option<Guid> session, Option<Size> printed, Answers<Grade, PictureReading> measured) {
        public Guid Id => opened.SourceId;
        public Option<Guid> SessionId => session;

        internal IO<PictureReading> Read(RhinoDoc doc, Grade grade)
            => from edits in mark.Read
               from papered in opened.Frame.Traverse(frame => Paper(doc, frame)).As()
               from held in opened.Frame.Traverse(frame => measured.Read(grade, prior => Measure(frame, grade, prior))).As().Map(static found => found.Flatten())
               select held.Map(static last => last.Value).IfNone(opened) with {
                   Revision = grade.Revision,
                   Changes = edits,
                   Measuring = opened.Frame.IsSome && held.Map(static last => last.Key) != Some(grade),
               };

        private IO<Unit> Paper(RhinoDoc doc, GradedFrame frame)
            => from stated in opened.Kept.Traverse(held => ViewList.Read(doc).Map(list => list.Entries.Find(entry => entry.Id == held.Entry).Bind(static entry => entry.Print))).As()
               from resolution in stated.Flatten().Match(Some: IO.pure, None: () => RenderSettingsSource.Read(doc, static settings => IO.lift(() => PrintResolution.Of(settings))))
               from papered in frame.Print(resolution.Paper(printed.IfNone(frame.Camera.Pixels)).Map(static paper => paper.Width))
               select papered;

        private IO<PictureReading> Measure(GradedFrame frame, Grade grade, Option<(Grade Grade, PictureReading Picture)> prior)
            => frame.Proxy(RenderPicture.ProxySide, proxy =>
                from plain in prior.Filter(last => last.Grade.Revision == grade.Revision).Map(static last => IO.pure(last.Picture))
                    .IfNone(() => Plain(proxy, prior.Map(static last => last.Picture).IfNone(opened)))
                from graded in (
                        from lit in Measured(proxy, grade.Shown, graph => Lit(graph, grade))
                        from omitted in grade.Shown == grade.Stack ? IO.pure(lit.Omitted)
                            : prior.Exists(last => (last.Grade.Revision, last.Grade.Stack) == (grade.Revision, grade.Stack)) ? IO.pure(plain.LutOmitted) : Measured(proxy, grade.Stack, static graph => Fin.Succ(Reading.Pure(graph.Omitted.Strict()).As()))
                        select plain with { LutOmitted = omitted, Levels = Some(lit.Levels) })
                    | @catch(static error => !error.Is(Errors.Cancelled), error => IO.lift(() => Session.Failed(error)).Map(_ => plain with { Levels = None }))
                select graded);
    }

    private static readonly TimeSpan s_grace = TimeSpan.FromSeconds(1);
    private static readonly ConditionalWeakTable<RhinoDoc, StateReading<PictureReading>> s_readings = [];
    private static readonly ConditionalWeakTable<RhinoDoc, Arrivals> s_arrivals = [];
    private static readonly PixelExtent s_grid = PixelExtent.Validated(108, 74).ThrowIfFail();
    private static readonly Measurement.Tones s_legible = new(s_grid, Fraction.Clamped(0.12f), Fraction.Clamped(0.88f));
    private static readonly ColorEncoding s_linearDisplay = new(ColorEncoding.Srgb.Gamut, new Transfer.Linear());
    private static readonly float s_labelHeadroom = ScopeKind.Stops.High;

    public Guid SourceId { get; init; }
    public long Revision { get; init; }
    internal Option<KeptGeneration> Kept { get; init; }
    public Option<GradedFrame> Previous { get; init; }
    public Gamut Working { get; init; } = Gamut.StandardRgb;
    public Option<CameraView> LiveCamera { get; init; }
    public Option<string> LiveCameraName { get; init; }
    public Option<string> LiveStyle { get; init; }

    [Description("Viewport that shows the picture: the one whose styles are compared, else one that stands at the camera of the picture, else the active one")]
    public Option<(Guid Viewport, CameraView Camera)> Viewer { get; init; }
    public Option<DocumentStamp> SceneStamp { get; init; }
    internal (long Model, long Cameras) PlanRevision { get; init; }
    internal HashMap<Guid, long> PlanPorts { get; init; }
    public Option<Tolerances> Tolerance { get; init; }
    public HashMap<Guid, (KeptGeneration Source, CameraView Camera)> Prints { get; init; }
    public Option<float> HighlightStops { get; init; }
    public Option<Angle> Accent { get; init; }
    public HashMap<Guid, PictureDifference> Reaches { get; init; }
    public Option<LevelsReading> Levels { get; init; }
    [Description("The levels are of an earlier grade, and those of this one are on their way")]
    internal bool Measuring { get; init; }
    [Description("Another picture is on its way. Until it is here the reading keeps the one before it")]
    internal bool Opening { get; init; }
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

    public bool Walking(Tolerances tolerances) => !Opening && Frame.Exists(frame => Viewer.Exists(viewer => !viewer.Camera.StandsWith(frame.Camera, tolerances)));

    public Fin<GradedFrame> RequiredFrame => Frame.ToFin(Fault.Of(RhinoReason.Missing, nameof(Frame)));

    public IO<Unit> Approach(RhinoDoc doc)
        => IO.lift(RequiredFrame)
            .Bind(frame => IO.lift(() => ignore(Session.StartAsync(ViewRows.Stand(doc, frame.Camera).Bracket(), nameof(Approach)))));

    public Option<FrameSample> Sample(UnitPoint at) => Frame.Bind(frame => frame.At(at));

    public Option<UnitPoint> Reached(Guid effect) => Reaches.Find(effect).Bind(PlaceOf);

    internal static Option<UnitPoint> PlaceOf(PictureDifference reach) => Conversions.Present(reach.Peak > 0f, reach.Place);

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

    public static StateReading<PictureReading> Of(RhinoDoc doc, StateSource<WorkspaceView> view)
        => s_readings.GetValue(doc, target => Followed(target, view, PictureCache.Of(target)));

    [Description("Measures the grade a viewport has just drawn, so the levels follow a slider while it is dragged")]
    internal static IO<Unit> Drew(RhinoDoc doc, EffectChain stack) => s_arrivals.GetOrCreateValue(doc).Drew(stack);

    private static StateReading<PictureReading> Followed(RhinoDoc doc, StateSource<WorkspaceView> view, PictureCache cache) {
        StateSource<EffectChain> stacks = EffectList.Source<GradeEffect, EffectChain>(doc);
        StateReading<Option<(Guid Viewport, CameraView Camera)>> live = CameraView.Live(doc, ViewportTarget.Active);
        Atom<long> revisions = Atom(0L);
        Atom<(long Model, long Cameras)> plan = Atom((Model: 0L, Cameras: 0L));
        Atom<HashMap<Guid, long>> ports = Atom(HashMap<Guid, long>());
        HostEvent<Unit> styles = (Viewports.ModeSwitched.In(doc).Signal() + DisplayModes.Changed.Signal()).PerTurn().Signal();
        HostEvent<Unit> model = (DocumentEvents.ModelChanged(doc) + DocumentEvents.PropertiesChanged.In(doc).Signal()).PerTurn()
            .Choose(_ => Some(plan.Swap(static revision => (revision.Model + 1, revision.Cameras)))).Signal();
        HostEvent<Unit> cameras = NamedTable.Catalog(NamedViewState.Table, SnapshotState.Table).Marks
            .Choose(serial => Conversions.Present(serial == doc.RuntimeSerialNumber, unit)).PerTurn()
            .Choose(_ => Some(plan.Swap(static revision => (revision.Model, revision.Cameras + 1)))).Signal();
        HostEvent<Unit> projections = Viewports.ProjectionChanged.In(doc).Choose(static args => Some(args.Viewport.Id)).PerTurn()
            .Choose(ids => Some(ports.Swap(revisions => ids.Distinct().Fold(revisions,
                static (all, id) => all.AddOrUpdate(id, all.Find(id).IfNone(0L) + 1))))).Signal();
        IO<long> changed = revisions.SwapIO(static value => value + 1);
        Arrivals arrivals = s_arrivals.GetOrCreateValue(doc);
        Conduit<Unit, Unit> arrived = arrivals.Posts;
        Answers<Option<Subject>, Option<Exposure>> pictures = new(cache.Lifetime, arrived.Post(unit));
        Answers<Option<KeptGeneration>, Option<GradedFrame>> comparisons = new(cache.Lifetime, arrived.Post(unit));
        Answers<bool, Option<DocumentMark>> scenes = new(cache.Lifetime, arrived.Post(unit));

        IO<Exposure> Open(Subject subject, Option<RenderSession> session, EffectChain stack, bool completed)
            => from scope in IO.env
               from mark in DocumentMark.Since(doc)
               from current in Scopes.Acquired(subject.Kept.Match(Some: held => KeptFrames.Find(doc, held, KeptSize.Picture),
                   None: () => session.Traverse(found => OpenLive(mark, found, stack, subject.Final, completed)).As()))
               from rebased in current.Bind(static graded => graded.Stamp).Traverse(mark.Rebase).As()
               from printed in subject.Kept.Traverse(static held => KeptFrames.Metadata(held, KeptSize.Print)).As()
               from revision in changed
               from edited in mark.Changed.Within(_ => arrived.Post(unit))
               from observed in session.Traverse(found => found.Changed(RenderWindowChange.State)
                   .Within(_ => arrived.Post(unit), Delivery.Posted)).As()
               from watched in current.Traverse(graded => Scopes.Forked(graded.Changed.ReduceIO(unit, (_, _) =>
                   changed.Bind(_ => arrived.Post(unit)).Map(static _ => Reduced.Continue(unit))))).As()
               select new Exposure(new PictureReading(current) {
                   Working = current.Map(static graded => graded.Working).IfNone(Gamut.StandardRgb), SourceId = subject.Id, Kept = subject.Kept,
               }, mark, subject.Session, printed.Flatten().Bind(static header => header.Camera).Map(static camera => camera.Pixels), new(scope, arrived.Post(unit)));

        IO<GradedFrame> OpenLive(DocumentMark mark, RenderSession session, EffectChain stack, bool final, bool completed)
            => from source in IO.lift(() => session.Document.IfNone(doc)).OnMainThread
               from stamp in source.Equals(doc) ? mark.Stamp : DocumentStamp.Of(source)
               from run in GradeEffect.Run(Some(source), stack)
               from camera in session.Camera
               from opened in GradedFrame.Open(run with { Rendering = !final, SourceDenoise = completed ? run.SourceDenoise : None },
                   session, camera, Some(stamp))
               select opened;

        IO<Option<(Guid Viewport, CameraView Camera)>> Viewing(Option<(Guid Viewport, CameraView Camera)> active,
            Option<ViewportComparison> compared, Option<GradedFrame> frame, Tolerances tolerances) {
            bool Shows((Guid Viewport, CameraView Camera) viewer)
                => compared.Match(Some: held => viewer.Viewport == held.ViewportId,
                    None: () => frame.ForAll(graded => viewer.Camera.StandsWith(graded.Camera, tolerances)));
            return active.ForAll(Shows) ? IO.pure(active)
                : CameraView.Read(doc, new ViewportSet.Every(ViewTypeFilter.All, Details: true)).Map(seen => seen.Find(Shows) || active);
        }

        IO<DocumentMark> watchScene =
            from opened in DocumentMark.Since(doc)
            from watched in opened.Changed.Within(_ => arrived.Post(unit))
            from styled in ViewportComparison.Watch(doc, view)
            select opened;

        IO<PictureReading> read =
            from shown in view.Read.Map(static views => views.Head.IfNone(static () => new WorkspaceView()))
            from stack in stacks.Read.Map(static read => read.Head.IfNone(EffectChain.Empty))
            let displayed = shown.ViewportComparison.IsSome ? stack : shown.DisplayGrade(stack)
            from held in pictures.Held.Map(static last => last.Bind(static answer => answer.Value))
            from local in QueueRun.Capture(doc).Bind(found => found.IsSome ? IO.pure(found) : RenderSession.Latest(document: Some(doc)))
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
                bool pinned = shown.Pinned.Exists(held => held.Prints.Values.Take(1).Any(kept => kept.Entry == entry));
                Option<KeptGeneration> pin = shown.Pinned.Filter(_ => pinned).Bind(held => held.Prints.Find(shown.Moment));
                return (pinned ? IO.pure(pin.IsSome) : ViewList.Contains(doc, entry)).Bind(present => present ? KeptFrames.Pair(entry, shown.Moment, pin)
                    : IO.pure((Current: Option<KeptGeneration>.None, Previous: Option<KeptGeneration>.None)));
            }).As()
            let wanted = saved.Match(
                Some: static pair => pair.Current.Map(static kept => new Subject(kept.Entry, Some(kept), None, Final: false)),
                None: () => session.Filter(found => shown.DismissedStop != Some(found.Id)
                        && state.Exists(static item => item.State.Valuable || item.State.Status is RenderStatus.Rendering or RenderStatus.Completed))
                    .Map(found => new Subject(found.Id, None, Some(found.Id), final)))
            let earlier = saved.Filter(_ => shown.Held<PictureTool.Compare>().IsSome).Bind(static pair => pair.Previous)
            let stops = shown.Held<PictureTool.Stops>().IsSome
            let staged = shown.ViewportComparison.IsSome || shown.ComparedModel.IsSome
            from answer in saved.IsNone && wanted.IsNone ? IO.pure(Option<(Option<Subject> Key, Option<Exposure> Value)>.None)
                : pictures.Read(wanted, _ => wanted.Traverse(subject => Open(subject, session, stack, completed)).As())
            let selected = saved.IsNone && wanted.IsNone ? held.Filter(static prior => prior.SessionId.IsSome) : wanted.Bind(_ => answer).Bind(static last => last.Value)
            from previous in comparisons.Read(earlier, _ => earlier.Traverse(kept => Scopes.Acquired(KeptFrames.Find(doc, kept, KeptSize.Picture))).As().Map(static found => found.Flatten()))
            from revision in revisions.ValueIO
            from drawn in arrivals.Shown(displayed)
            from picture in selected.Traverse(exposure => exposure.Read(doc, new Grade(revision, stack, drawn, stops, shown.Scope.Plot.Filter(_ => stops)))).As()
            from scene in scenes.Read(staged, _ => staged ? watchScene.Map(Some) : IO.pure(Option<DocumentMark>.None))
            from stamp in scene.Bind(static last => last.Value).Filter(_ => staged).Traverse(static mark => mark.Stamp).As()
            from tolerances in Tolerances.Read(doc)
            from active in live.Read
            let result = picture.IfNone(static () => new PictureReading(None))
            from viewer in Viewing(active, shown.ViewportComparison, result.Frame, tolerances)
            from followed in cache.Follow(stamp.Bind(now => viewer.Map(seen => (now, seen.Camera))))
            from projection in IO.lift(() => (
                Sheets: result.Frame.Map(graded => Sheeted(doc, graded.Camera.Sheet)).IfNone(HashMap<Key, Transform>()),
                Live: Optional(doc.Views.ActiveView).Map(static view => view.ActiveViewport).Filter(port => active.Exists(current => current.Viewport == port.Id)).Map(static port => {
                    using DisplayModeDescription? style = port.DisplayMode;
                    return (port.Name, Style: Optional(style?.LocalName));
                }))).OnMainThread
            select result with {
                Sheets = projection.Sheets,
                Opening = wanted.IsSome && answer.Map(static last => last.Key) != Some(wanted),
                Previous = previous.Filter(last => last.Key == earlier).Bind(static last => last.Value),
                LiveCamera = active.Map(static current => current.Camera),
                LiveCameraName = projection.Live.Map(static port => port.Name).Filter(static name => !string.IsNullOrWhiteSpace(name)),
                LiveStyle = projection.Live.Bind(static port => port.Style),
                Viewer = viewer,
                SceneStamp = stamp,
                PlanRevision = plan.Value,
                PlanPorts = ports.Value,
                Tolerance = Some(tolerances),
                Active = state.Filter(static item => item.State.Runs),
                Stopped = stopped.Filter(item => item.Id == result.SourceId),
                Reaches = cache.Reaches(result.SourceId, result.Revision, stack),
            };
        HostEvent<Unit> renderChanged = RenderEvents.WindowCloned.Signal()
            + RenderEvents.EngineBusy.Signal()
            + (RenderEvents.Finished.In(doc).Signal() + RenderEvents.RhinoSettingsChanged.In(doc).Signal());
        return new StateReading<PictureReading>(cache.Read(read),
            Source.merge(view.Changed, stacks.Changed, cache.Changed, arrived.Source, live.Changed,
                model.Feed, cameras.Feed, projections.Feed, styles.Feed, KeptFrames.Changed.Signal().Feed, renderChanged.Feed,
                RenderJob.Changed.Feed, ViewList.Marks.Choose(serial => Conversions.Present(serial == doc.RuntimeSerialNumber, unit)).Feed));
    }

    private static HashMap<Key, Transform> Sheeted(RhinoDoc doc, Rectangle3d sheet)
        => toHashMap(toSeq(doc.Views.GetViewList(ViewTypeFilter.All)).Choose(view => view.ActiveViewport.ToSheet(sheet)
            .Map(xform => ((Key)new Key.Ordinal(view.RuntimeSerialNumber), xform))));

    // --- [MEASUREMENTS]

    private static IO<T> Measured<T>(GradedFrame proxy, EffectChain stack, Func<EffectGraph, Fin<Reading<T>>> read)
        => use(proxy.Run(graph => read(graph).Map(reading => (graph.Root, reading)), stack.Supplied(proxy.Source.Roles), proxy.Extent), static ran => ran.Picture.Dispose())
            .Map(static ran => ran.Value).Bracket();

    private static IO<PictureReading> Plain(GradedFrame proxy, PictureReading picture) {
        Picture.Frame frame = new();
        Picture shown = frame.Converted(ColorEncoding.Linear(picture.Working), ColorEncoding.Srgb);
        Reading<PictureReading> reading = (
                frame.Read(new Measurement.Percentiles(ScopeKind.HighlightQuantile) { Working = picture.Working }),
                shown.Read(new Measurement.Statistics(PixelMeasure.Spread)),
                shown.Read(new Measurement.Statistics { LightPower = 1f, ChromaPower = 1f }).ToOption())
            .Apply((levels, spread, vivid) => picture with {
                HighlightStops = levels.Head.Filter(static light => light is > 0f and < float.PositiveInfinity).Map(Metering.Stops),
                Accent = vivid.Filter(_ => spread.Mean.X > 7f / byte.MaxValue).Bind(static colors => Hue(colors.Mean.AsVector3())),
            }).As();
        return Measured(proxy, EffectChain.Empty, _ => Fin.Succ(reading));
    }

    private static Option<Angle> Hue(Vector3 rgb) {
        float peak = float.Max(rgb.X, float.Max(rgb.Y, rgb.Z));
        return peak is > 0f and < float.PositiveInfinity
            ? Some(new Unicolour(ColourSpace.Rgb, float.Max(0f, rgb.X / peak), float.Max(0f, rgb.Y / peak), float.Max(0f, rgb.Z / peak)).Oklch.H)
                .Filter(double.IsFinite).Map(static hue => Angle.FromDegrees(hue))
            : None;
    }

    private static Fin<Reading<(Seq<Effect> Omitted, LevelsReading Levels)>> Lit(EffectGraph graph, Grade grade)
        => graph.AtStage(EffectStage.Formation).Map(baseline => {
            (Picture light, EffectContext scene) = graph.LightStep;
            Picture linear = graph.Root.Converted(graph.Context.Encoding, s_linearDisplay);
            ColorEncoding sceneLinear = ColorEncoding.Linear(scene.Working);
            Measurement.Histogram histogram = new(ScopeKind.Bins);
            Reading<Seq<ReadOnlyMemory<uint>>> bars = linear.Read(histogram);
            Reading<Seq<ReadOnlyMemory<uint>>> formed = ReferenceEquals(baseline.Root, graph.Root) && baseline.Context.Encoding == graph.Context.Encoding
                ? bars : baseline.Root.Converted(baseline.Context.Encoding, s_linearDisplay).Read(histogram);
            Option<(VideoScope Kind, Picture Shown)> plot = grade.Plot.Map(kind => (kind, kind is VideoScope.Chromaticity ? linear : graph.Root.Converted(graph.Context.Encoding, ColorEncoding.Srgb)));
            return (
                    bars, formed, linear.Read(new Measurement.Clipping(new LevelRange(0f, 1f))),
                    Conversions.Present(grade.Stops, light.Converted(scene.Encoding, sceneLinear).Exposed(-s_labelHeadroom))
                        .Traverse(surface => Toned(surface, new Measurement.Tones(s_grid, Fraction.MinValue, Fraction.MaxValue) { Working = sceneLinear.Gamut })),
                    plot.Traverse(static held => held.Shown.Read(new Measurement.Scope(held.Kind))),
                    plot.Traverse(static held => held.Shown.Read(new Measurement.ScopeCells(held.Kind))))
                .Apply((counts, reference, clipped, labelled, planes, cells) => (graph.Omitted.Strict(), new LevelsReading(
                    counts.Map(static bins => new ToneHistogram(bins)).Strict(), new ToneHistogram(reference.Last.IfNone(default(ReadOnlyMemory<uint>))),
                    Conversions.Present(clipped.Count > 0, clipped).Map(static shares => (Fraction.Clamped(shares.Below.W), Fraction.Clamped(shares.Above.W))),
                    labelled.ToSeq().Bind(static grid => Labels(grid)),
                    from kind in grade.Plot
                    from fields in planes.Bind(static stated => stated.Traverse(static plane => plane.TryGetMemory(out ReadOnlyMemory<float> values)
                        ? ToneScope.Density(plane.Width, plane.Height, values).ToOption() : None).As())
                    from places in cells
                    select (kind, fields, places)))).As();
        });

    [Description("Tones of a picture as a viewport shows it, for the ink of what lies over it")]
    internal static Reading<Option<ToneField.Grid>> Legible(Picture shown) => Toned(shown.Converted(ColorEncoding.Srgb, s_linearDisplay), s_legible).ToOption();

    private static Reading<ToneField.Grid> Toned(Picture picture, Measurement.Tones tones)
        => picture.Read(tones).Map(static cells => new ToneField.Grid(default, cells.Width, cells.Height,
            cells.Span.ToArray().Cast<Option<LevelRange>>().Select(static cell => cell.Bind(static range => LuminanceRange.Of(range.Low, range.High))).ToArray()));

    private static Seq<(UnitPoint At, int Stops)> Labels(ToneField.Grid grid) {
        int low = int.CreateChecked(ScopeKind.Stops.Low) / ScopeKind.ContourInterval;
        int high = int.CreateChecked(ScopeKind.Stops.High) / ScopeKind.ContourInterval;
        Vector2 margin = new(1.5f / grid.Columns, 1.5f / grid.Rows);
        UnitRect area = new(UnitPoint.Clamped(margin), UnitPoint.Clamped(Vector2.One - margin));
        Seq<(int Stops, float Level, UnitPoint Near)> targets = toSeq(Enumerable.Range(low + 1, high - low - 1)).Map(static tick => {
            int stops = tick * ScopeKind.ContourInterval;
            float light = Metering.Light(stops - s_labelHeadroom);
            return (stops, light, UnitPoint.Clamped(new Vector2(float.Lerp(0.12f, 0.88f, (stops - ScopeKind.Stops.Low) / ScopeKind.Stops.Span), 0.54f)));
        });
        return grid.Crossings(targets, area, static cell => double.Lerp(cell.Darkest, cell.Lightest, 0.5d)).Map(static crossing => (crossing.At, crossing.Id)).Strict();
    }
}
