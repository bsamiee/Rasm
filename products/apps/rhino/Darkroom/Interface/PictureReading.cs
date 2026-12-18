using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Darkroom.Looks;
using Darkroom.Queue;
using MathNet.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record LevelsReading(
    Samples PictureHistogram, Samples PlainHistogram,
    Fraction Burnt, Seq<(UnitPoint At, int Stops)> StopLabels, Option<Figure.Field> ScopePlot);

internal sealed record PictureReading(Option<GradedFrame> Frame) {
    public Guid SourceId { get; init; }
    public long Revision { get; init; }
    public Option<GradedFrame> Previous { get; init; }
    public Gamut Working { get; init; } = Gamut.StandardRgb;
    public Option<CameraView> LiveCamera { get; init; }
    public Option<Tolerances> Tolerance { get; init; }
    public HashMap<Guid, CameraView> Prints { get; init; }
    public float Highlight995Stops { get; init; }
    public Samples PlainHistogram { get; init; } = new(ReadOnlyMemory<float>.Empty);
    public HashMap<Guid, MeasuredValue.Reach> Reaches { get; init; }
    public Option<LevelsReading> Levels { get; init; }
    public Option<ToneField.Grid> Tones { get; init; }
    public DocumentChanges Changes { get; init; } = DocumentChanges.Empty;
    public Option<(Guid Id, RenderSessionState State)> Stopped { get; init; }
    public Option<(Guid Id, RenderSessionState State)> Active { get; init; }
    public Seq<Effect> LutOmitted { get; init; }
    private HashMap<Key, Transform> Sheets { get; init; }

    public bool Walking(Tolerances tolerances) => Frame.Exists(frame => LiveCamera.Exists(live => !live.Pose.Matches(frame.Camera.Pose, tolerances)));

    public IO<Unit> Approach(RhinoDoc doc)
        => IO.lift(Frame.ToFin(Fault.Of(RhinoReason.Missing, nameof(Frame))))
            .Bind(frame => new CameraMove(new ViewportSet.One(new ViewportTarget.Active()), frame.Camera.Pose, DarkroomInterface.Move.Length,
                static share => DarkroomInterface.Move.Easing.At(Fraction.Clamped((float)share)).Map(static at => at.Progress).IfNone(share),
                new Redraw.AllViews()) { Clock = DarkroomPlugIn.Clock }.Drive(doc))
            .Bind(static motion => motion.Completed);

    public Option<FrameSample> Sample(UnitPoint at) => Frame.Bind(frame => frame.At(at));

    public Option<UnitPoint> SpotFor(Guid effectId, UnitPoint fallback)
        => Frame.Map(_ => Reaches.Find(effectId).Filter(static reach => reach.Peak > 0f).Map(static reach => reach.Place).IfNone(fallback));

    public Option<UnitPoint> Projected(Spot spot)
        => Sheets.Find(spot.Region)
            .Map(sheet => sheet * new Point3d(spot.Share.X, spot.Share.Y, 0d))
            .Bind(static point => (Fraction.Validated((float)point.X), Fraction.Validated((float)point.Y))
                .Apply(static (across, down) => new UnitPoint(across, down)).As().ToOption());

    // --- [SOURCES]

    private static readonly ConditionalWeakTable<RhinoDoc, StateReading<PictureReading>> s_readings = [];

    public static StateReading<PictureReading> Of(RhinoDoc doc, StateSource<DarkroomView> view) => s_readings.GetValue(doc, target => Reading(target, view, PictureCache.Of(target)));

    private static StateReading<PictureReading> Reading(RhinoDoc doc, StateSource<DarkroomView> view, PictureCache cache) {
        StateSource<EffectChain> stacks = StackEffect.Of<DarkroomEffect>(doc);
        ViewportTarget.Active target = new();
        Ref<Option<Owned<Exposure>>> slot = Ref(Option<Owned<Exposure>>.None);
        Atom<long> revisions = Atom(0L);
        IO<long> changed = revisions.SwapIO(static value => value + 1);
        Conduit<Unit, Unit> arrived = Conduit.make(Buffer<Unit>.Newest(1));

        IO<Exposure> Open(Guid id, int moment, Option<DateTime> written,
            Func<DocumentMark, IO<Option<GradedFrame>>> frame, IO<Option<GradedFrame>> previous, Option<RenderSession> session = default, bool final = false)
            => Scopes.Replace(slot,
                from mark in Scopes.Acquired(DocumentEvents.Since(doc))
                from current in Scopes.Acquired(frame(mark))
                from prior in Scopes.Acquired(previous)
                from revision in changed
                let exposure = new Exposure(id, moment, written, current, prior, mark, session.Map(static found => found.Id), final)
                from edited in mark.Changed.PerTurn().Within(_ => exposure.Edit.SwapIO(static number => number + 1).Bind(_ => arrived.Post(unit)))
                from observed in session.Traverse(found => found.Events.Of<RenderWindowEvent.SessionStateChanged>()
                    .Within(_ => arrived.Post(unit), Delivery.Posted)).As()
                from watched in current.Traverse(graded => Scopes.Forked(graded.Changed.ReduceIO(unit, (_, _) =>
                    changed.Bind(_ => arrived.Post(unit)).Map(static _ => Reduced.Continue(unit))))).As()
                select exposure).Scoped(Some(cache.Lifetime));

        IO<PictureReading> read =
            from shown in view.Read.Map(static views => views.Head.IfNone(static () => new DarkroomView()))
            from stack in stacks.Read.Map(static read => read.Head.IfNone(EffectChain.Empty))
            from held in atomicIO(() => slot.Value.Map(static owned => owned.Value))
            from local in RenderJob.Current(doc).Bind(found => found.IsSome ? IO.pure(found) : RenderSession.Latest(new Renderer.Current(), Some(doc)))
            from session in local.Map(static found => IO.pure(Some(found))).IfNone(() =>
                held.Bind(static picture => picture.Session).Traverse(RenderSession.Find).As().Map(static found => found.Flatten()))
            from state in session.Traverse(static found => found.State.Map(status => (found.Id, State: status))).As()
            let stopped = state.Filter(static item => item.State.Valuable
                && (item.State.Canceled || item.State.Status is RenderStatus.Canceled or RenderStatus.Aborted or RenderStatus.Failed))
            let final = stopped.IsSome || state.Exists(static item => item.State.Status is RenderStatus.Completed)
            let inProgress = state.Exists(static item => item.State.Status is RenderStatus.Rendering or RenderStatus.Paused)
                || stopped.Exists(item => shown.DismissedStop != Some(item.Id) && held.Exists(opened => opened.Id == item.Id))
            from selected in shown.Entry.Filter(_ => !inProgress).Match(
                Some: entry => KeptFrames.Written(entry, shown.Moment, KeptSize.Picture).Bind(written =>
                    held.Filter(prior => prior.Id == entry && prior.Moment == shown.Moment && prior.Written == written)
                        .Map(static value => IO.pure(value)).IfNone(() => Open(entry, shown.Moment, written,
                            _ => KeptFrames.Find(doc, entry, shown.Moment, KeptSize.Picture, written: written),
                            KeptFrames.Find(doc, entry, shown.Moment, KeptSize.Picture, KeptSlot.Previous))).Map(static value => Some(value))),
                None: () => session.Filter(found => held.ForAll(prior => prior.Id != found.Id || (final && !prior.Final))
                        && state.Exists(static item => item.State.Valuable || item.State.Status is RenderStatus.Rendering or RenderStatus.Completed))
                    .Match(Some: found => Open(found.Id, 0, None, mark =>
                            from stamp in mark.Stamp
                            from run in DarkroomEffect.Definition.Run(Some(doc), stack)
                            from camera in found.Camera
                            from opened in GradedFrame.Open(run, found, camera, Some(stamp))
                            select Some(opened), IO.pure(Option<GradedFrame>.None), Some(found), final).Map(static value => Some(value)),
                        None: () => IO.pure(held.Filter(static prior => prior.Written.IsNone))))
            from revision in revisions.ValueIO
            from picture in selected.Traverse(exposure => exposure.Read(revision, stack, shown.Scope)).As()
            from tolerances in Tolerances.Read(doc)
            from live in IO.lift(() => Optional(doc.Views.ActiveView)).OnMainThread.Bind(found => found.Traverse(_ => new CameraSource.Port(target).Read(doc)).As())
            let result = picture.IfNone(static () => new PictureReading(None))
            from sheets in IO.lift(() => result.Frame.Map(graded => Sheeted(doc, graded.Camera.Sheet)).IfNone(HashMap<Key, Transform>())).OnMainThread
            select result with {
                Sheets = sheets,
                LiveCamera = live,
                Tolerance = Some(tolerances),
                Active = state.Filter(static item => item.State.Status is RenderStatus.Initializing or RenderStatus.Rendering or RenderStatus.Paused),
                Stopped = stopped.Filter(item => item.Id == result.SourceId),
                Reaches = cache.Reaches(result.SourceId, result.Revision, stack),
            };
        return new StateReading<PictureReading>(
            IO.env.Bind(scope => IO.liftVAsync(() => cache.Reading.Writer.WriteAsync(unit, scope.Token).ToUnit())
                .Bind(_ => read.Bracket().Scoped(Some(scope)).Ensuring(IO.lift(() => ignore(cache.Reading.Reader.TryRead(out _))))).Uninterrupted),
            Source.merge(view.Changed, stacks.Changed, cache.Changed, arrived.Source,
                RenderJob.Changed.Feed, RenderingEvent.Events.Of<RenderingEvent.Cloned>().Signal().Feed,
                RenderingEvent.Events.Of<RenderingEvent.EngineStateChanged>().Signal().Feed,
                RenderingEvent.Events.Of<RenderingEvent.Finished>().In(doc).Signal().Feed, CameraSource.Live(doc, target).Signal().Feed));
    }

    private sealed class Exposure(Guid id, int moment, Option<DateTime> written, Option<GradedFrame> frame, Option<GradedFrame> previous,
        DocumentMark mark, Option<Guid> session, bool final) {
        public Guid Id => id;
        public int Moment => moment;
        public Option<DateTime> Written => written;
        public Option<Guid> Session => session;
        public bool Final => final;
        public Atom<long> Edit { get; } = Atom(0L);

        private readonly Atom<Option<(EffectChain Stack, ScopeKind Scope, PictureReading Picture)>> _grade =
            Atom(Option<(EffectChain Stack, ScopeKind Scope, PictureReading Picture)>.None);
        private readonly Atom<Option<(long Edit, DocumentChanges Changes)>> _changes = Atom(Option<(long Edit, DocumentChanges Changes)>.None);

        public IO<PictureReading> Read(long revision, EffectChain stack, ScopeKind scope)
            => frame.Match(
                Some: graded => {
                    IO<PictureReading> reading = _grade.ValueIO.Bind(cached => {
                        Option<(EffectChain Stack, ScopeKind Scope, PictureReading Picture)> current = cached.Filter(held => held.Picture.Revision == revision);
                        IO<PictureReading> rendered = graded.Proxy(RenderPicture.ProxySide, proxy =>
                            current.Map(static held => IO.pure(held.Picture)).IfNone(() => Plain(proxy, new PictureReading(frame) {
                                Previous = previous, Working = graded.Working, SourceId = id, Revision = revision,
                            })).Bind(plain => plain.Graded(proxy, stack, scope)));
                        return current.Filter(held => held.Stack == stack && held.Scope == scope).Map(static held => IO.pure(held.Picture))
                            .IfNone(() => rendered.Bind(picture => _grade.SwapIO(_ => Some((stack, scope, picture))).Map(_ => picture)));
                    });
                    return from edits in Changes(graded) from picture in reading select picture with { Changes = edits };
                },
                None: static () => IO.pure(new PictureReading(None)));

        private IO<DocumentChanges> Changes(GradedFrame graded)
            => from edit in Edit.ValueIO
               from found in _changes.ValueIO
               from changes in found.Filter(prior => prior.Edit == edit).Map(static prior => IO.pure(prior.Changes)).IfNone(() => Observed(graded, edit))
               select changes;

        private IO<DocumentChanges> Observed(GradedFrame graded, long edit)
            => from next in graded.Stamp.Filter(_ => written.IsSome).Match(Some: stamp => mark.Stamp.Map(current => DocumentEvents.Diff(stamp, current)), None: () => mark.Read)
               from stored in _changes.SwapIO(_ => Some((edit, next)))
               select next;
    }

    // --- [MEASUREMENTS]

    private static readonly PixelExtent s_grid = PixelExtent.Validated(108, 74).ThrowIfFail();

    private static IO<PictureReading> Plain(GradedFrame proxy, PictureReading picture)
        => IO.lift(ScopeKind.Histogram.Scoped(picture.Working)).Bind(histogram => {
            PixelPass.Frame input = new();
            PixelPass.Measured levels = new(input, new Measurement.Percentiles(0.01f, 0.995f, Some(picture.Working)));
            PixelPass.Measured bars = new(input, new Measurement.Scope(histogram));
            return use(proxy.Run(EffectChain.Empty, proxy.Extent, [levels, bars]), static ran => ran.Picture.Dispose())
                .Map(ran => picture with {
                    Highlight995Stops = ran.Measured.Find(levels).Map(static result => result is MeasuredValue.Levels { High: > 0f } sample
                        ? float.Log2(sample.High / Metering.MiddleGray) : 0f).IfNone(0f),
                    PlainHistogram = Histogram(ran.Measured, bars),
                }).Bracket();
        });

    private IO<PictureReading> Graded(GradedFrame proxy, EffectChain stack, ScopeKind scope) {
        Fin<(PixelPass Output, Seq<PixelPass.Measured> Readings, Func<HashMap<PixelPass.Measured, MeasuredValue>, PictureReading> Value)> Select(EffectGraph graph) {
            PixelPass light = graph.LightStep.Pass;
            PixelPass.Measured display = new(graph.Root, new Measurement.Tones(s_grid, graph.Context.Working, 0.12f, 0.88f));
            PixelPass.Measured scene = new(light, new Measurement.Tones(s_grid, Working, 0.12f, 0.88f));
            PixelPass.Measured clipping = new(graph.Root, new Measurement.Clipping(new LevelRange(0f, 253f / byte.MaxValue)));
            return from histogram in ScopeKind.Histogram.Scoped(Working)
                   from plot in Some(scope).Filter(static shown => shown != ScopeKind.Histogram).Traverse(shown => shown.Scoped(Working)).As()
                   let bars = new PixelPass.Measured(light, new Measurement.Scope(histogram))
                   let field = plot.Map(kind => new PixelPass.Measured(graph.Root, new Measurement.Scope(kind)))
                   let requests = Seq(display, scene, clipping, bars).Distinct() + field.ToSeq()
                   select (graph.Root, requests, new Func<HashMap<PixelPass.Measured, MeasuredValue>, PictureReading>(readings => this with {
                       LutOmitted = graph.Omitted.Strict(),
                       Tones = readings.Find(display).Bind(static result => result is MeasuredValue.Tones tones ? Some(tones.Grid) : Option<ToneField.Grid>.None),
                       Levels = Some(new LevelsReading(Histogram(readings, bars), PlainHistogram,
                           readings.Find(clipping).Map(result => result is MeasuredValue.Clipped clipped
                               ? Fraction.Clamped(clipped.Above.Max() / ((float)proxy.Extent.Width * proxy.Extent.Height)) : Fraction.MinValue).IfNone(Fraction.MinValue),
                           readings.Find(scene).ToSeq().Bind(static result => result is MeasuredValue.Tones tones ? Labels(tones.Grid) : Seq<(UnitPoint, int)>()),
                           field.Bind(readings.Find).Bind(static result => result is MeasuredValue.Counts counts ? counts.Planes.Last : None)
                               .Bind(static plane => plane.TryGetMemory(out ReadOnlyMemory<float> values)
                                   ? Figure.Field.Validated(plane.Width, plane.Height, new Samples(MemoryMarshal.ToEnumerable(values)
                                       .Select(static count => (float)SpecialFunctions.Log1p(count)).ToArray())).ToOption()
                                   : None))),
                   }));
        }

        return use(proxy.Run(Select, stack, proxy.Extent), static ran => ran.Picture.Dispose())
            .Map(static ran => ran.Value(ran.Measured)).Bracket();
    }

    private static Samples Histogram(HashMap<PixelPass.Measured, MeasuredValue> readings, PixelPass.Measured bars)
        => new(readings.Find(bars).Bind(static result => result is MeasuredValue.Counts counts ? counts.Planes.Last : None)
            .Bind(static plane => plane.TryGetMemory(out ReadOnlyMemory<float> samples) ? Some(samples) : None).IfNone(ReadOnlyMemory<float>.Empty));

    private static Seq<(UnitPoint At, int Stops)> Labels(ToneField.Grid grid)
        => toSeq(Enumerable.Range(0, grid.Cells.Length)
            .Select(index => (At: index, Light: grid.Cells.Span[index]))
            .Where(static cell => cell.Light.Lightest > 0f)
            .Select(static cell => (cell.At, Stops: float.Log2((cell.Light.Darkest + cell.Light.Lightest) / (2f * Metering.MiddleGray))))
            .GroupBy(static cell => 2 * int.Clamp(int.CreateSaturating(float.Round(cell.Stops / 2f, MidpointRounding.ToEven)), -3, 2))
            .Select(group => (group.MinBy(cell => float.Abs(cell.Stops - group.Key)).At, Stops: group.Key))
            .Select(cell => (new UnitPoint(Fraction.Clamped((cell.At % grid.Columns + 0.5f) / grid.Columns),
                Fraction.Clamped((cell.At / grid.Columns + 0.5f) / grid.Rows)), cell.Stops))).Strict();

    // --- [PROJECTION]

    private static HashMap<Key, Transform> Sheeted(RhinoDoc doc, Rectangle3d sheet)
        => toHashMap(toSeq(doc.Views.GetViewList(ViewTypeFilter.All)).Choose(view => Homography(view.ActiveViewport,
            sheet).Map(xform => ((Key)new Key.Ordinal(view.RuntimeSerialNumber), xform))));

    private static Option<Transform> Homography(RhinoViewport viewport, Rectangle3d sheet) {
        Point3d corner = sheet.Plane.PointAt(sheet.X.T0, sheet.Y.T1);
        Transform screen = viewport.GetTransform(CoordinateSystem.World, CoordinateSystem.Screen) * new Transform {
            M00 = sheet.Plane.XAxis.X * sheet.X.Length, M01 = -sheet.Plane.YAxis.X * sheet.Y.Length, M03 = corner.X,
            M10 = sheet.Plane.XAxis.Y * sheet.X.Length, M11 = -sheet.Plane.YAxis.Y * sheet.Y.Length, M13 = corner.Y,
            M20 = sheet.Plane.XAxis.Z * sheet.X.Length, M21 = -sheet.Plane.YAxis.Z * sheet.Y.Length, M23 = corner.Z,
            M33 = 1d,
        };
        Transform planar = new() {
            M00 = screen.M00, M01 = screen.M01, M03 = screen.M03,
            M10 = screen.M10, M11 = screen.M11, M13 = screen.M13,
            M22 = 1d,
            M30 = screen.M30, M31 = screen.M31, M33 = screen.M33,
        };
        return planar.TryGetInverse(out Transform shared)
            ? Some(shared * new Transform { M00 = viewport.Size.Width, M11 = viewport.Size.Height, M22 = 1d, M33 = 1d })
            : None;
    }
}
