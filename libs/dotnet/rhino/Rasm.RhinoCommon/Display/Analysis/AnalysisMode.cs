using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union SurfaceAnalysis(
    ZebraAnalysisSettingsState, CurvatureAnalysisSettingsState, DraftAngleAnalysisSettingsState, EmapAnalysisSettingsState, IsoDrawEffect) {
    internal IO<T> Preview<T>(
        Func<EmapAnalysisSettingsState, IO<T>> environment, Func<IsoDrawEffect, IO<T>> contours,
        Func<(rhino_preview_kind Kind, rhino_preview_data Data), IO<T>> native)
        => this switch {
            EmapAnalysisSettingsState settings => environment(settings),
            IsoDrawEffect effect => IO.lift((
                    Conversions.Known(effect.DrawMode),
                    Fault.Unless(effect.UsedBandColorCount is >= 0 and <= 10, RhinoReason.OutOfRange, effect.UsedBandColorCount),
                    Fault.Unless(effect.DrawMode is IsoDrawMode.None || effect.Frequency > 0, RhinoReason.OutOfRange, effect.Frequency))
                .Apply((_, _, _) => effect).As()).Bind(contours),
            ZebraAnalysisSettingsState settings => native((rhino_preview_kind.zebra, new() {
                zebra = new() {
                    thickness = settings.StripeThickness,
                    stripe = Native.Argb(settings.StripeColor),
                    vertical = settings.VerticalStripes,
                    isocurves = settings.ShowIsoCurves,
                },
            })),
            CurvatureAnalysisSettingsState settings => IO.lift(Conversions.Known(settings.Style)).Bind(style =>
                native((rhino_preview_kind.curvature, new() {
                    curvature = new() {
                        style = (int)style,
                        gaussian = settings.GaussRange,
                        mean = settings.MeanRange,
                        minimum_radius = settings.MinRadiusRange,
                        maximum_radius = settings.MaxRadiusRange,
                        isocurves = settings.ShowIsoCurves,
                    },
                }))),
            DraftAngleAnalysisSettingsState settings => IO.lift(Fault.Unless(settings.UpDirection.IsValid && !settings.UpDirection.IsZero, RhinoReason.Invalid, settings.UpDirection))
                .Bind(_ => native((rhino_preview_kind.draft_angle, new() {
                    draft_angle = new() { degrees = settings.AngleRange, up = settings.UpDirection, isocurves = settings.ShowIsoCurves },
                }))),
        };
}

[SmartEnum]
public sealed partial class CurvatureRange {
    public static readonly CurvatureRange Auto = new(
        IO.lift(VisualAnalysisMode.CurvatureColorAutoRange).OnMainThread,
        static (meshes, state) => Fault.Unless(CurvatureAnalysisSettings.CalculateCurvatureAutoRange(meshes, ref state), RhinoReason.Declined, meshes.Count).Map(_ => state));

    public static readonly CurvatureRange Max = new(
        IO.lift(VisualAnalysisMode.CurvatureColorMaxRange).OnMainThread,
        static (meshes, state) => Fault.Unless(CurvatureAnalysisSettings.CalculateCurvatureMaxRange(meshes, state), RhinoReason.Declined, meshes.Count).Map(_ => state));

    public IO<Unit> Adjust { get; }

    public IO<CurvatureAnalysisSettingsState> Of(Seq<Mesh> meshes, Option<CurvatureAnalysisSettings.CurvatureStyle> style = default)
        => IO.lift(Fault.Unless(!meshes.IsEmpty, RhinoReason.Missing, nameof(meshes))
                .Bind(_ => style.Traverse(static value => Conversions.Known(value)).As()))
            .Bind(_ => AnalysisMode.CurvatureColor.Settings.Read)
            .Bind(state => IO.lift(() => {
                state.Style = style.IfNone(state.Style);
                return Calculate(meshes, state);
            })).OnMainThread;

    [UseDelegateFromConstructor]
    private partial Fin<CurvatureAnalysisSettingsState> Calculate(Seq<Mesh> meshes, CurvatureAnalysisSettingsState state);
}

public sealed record AnalysisChange(Seq<Guid> Changed, Seq<Guid> Unchanged, Seq<Guid> Unsupported, Seq<Guid> Missing);

public record AnalysisMode(Guid Id) {
    public static AnalysisMode<EdgeAnalysisSettingsState> Edge { get; } = new(
        VisualAnalysisMode.RhinoEdgeAnalysisModeId,
        EdgeAnalysisSettings.GetCurrentState,
        EdgeAnalysisSettings.UpdateFromState,
        static state => (state.ShowEdgeColor.ToArgb(), state.ShowEdges));

    public static AnalysisMode<ZebraAnalysisSettingsState> Zebra { get; } = new(
        VisualAnalysisMode.RhinoZebraStripeAnalysisModeId,
        ZebraAnalysisSettings.GetCurrentState,
        ZebraAnalysisSettings.UpdateFromState,
        static state => (state.VerticalStripes, state.ShowIsoCurves, state.StripeColor.ToArgb(), state.StripeThickness));

    public static AnalysisMode<CurvatureAnalysisSettingsState> CurvatureColor { get; } = new(
        VisualAnalysisMode.RhinoCurvatureColorAnalyisModeId,
        CurvatureAnalysisSettings.GetCurrentState,
        CurvatureAnalysisSettings.UpdateFromState,
        static state => (state.GaussRange, state.MeanRange, state.MinRadiusRange, state.MaxRadiusRange, state.Style, state.ShowIsoCurves));

    public static AnalysisMode<DraftAngleAnalysisSettingsState> DraftAngle { get; } = new(
        VisualAnalysisMode.RhinoDraftAngleAnalysisModeId,
        DraftAngleAnalysisSettings.GetCurrentState,
        DraftAngleAnalysisSettings.UpdateFromState,
        static state => (state.AngleRange, state.ShowIsoCurves, state.UpDirection));

    public static AnalysisMode<ThicknessAnalysisSettingsState> Thickness { get; } = new(
        VisualAnalysisMode.RhinoThicknessAnalysisModeId,
        static () => {
            ThicknessAnalysisSettingsState state = ThicknessAnalysisSettings.GetCurrentState();
            state.ShowIsoCurves = ThicknessAnalysisSettings.ShowIsoCurves;
            return state;
        },
        ThicknessAnalysisSettings.UpdateFromState,
        static state => (state.DistanceRange, state.ShowIsoCurves));

    public static AnalysisMode<EmapAnalysisSettingsState> EnvironmentMap { get; } = new(
        VisualAnalysisMode.RhinoEmapAnalysisModeId,
        EmapAnalysisSettings.GetCurrentState,
        static state => (EmapAnalysisSettings.FileName, EmapAnalysisSettings.BlendWithObjectColor, EmapAnalysisSettings.ShowIsoparams) =
            (state.FileName, state.BlendWithObjectColor, state.ShowIsoparams),
        static state => (state.FileName, state.BlendWithObjectColor, state.ShowIsoparams));

    public static AnalysisMode<DirectionAnalysisSettingsState> Direction { get; } = new(
        VisualAnalysisMode.RhinoDirectionAnalysisModeId,
        DirectionAnalysisSettings.GetCurrentState,
        static state => (DirectionAnalysisSettings.Direction, DirectionAnalysisSettings.U, DirectionAnalysisSettings.V, DirectionAnalysisSettings.Color) =
            (state.Direction, state.U, state.V, state.Color),
        static state => (state.Direction, state.U, state.V, state.Color.ToArgb()));

    public static AnalysisMode<EndAnalysisSettingsState> End { get; } = new(
        VisualAnalysisMode.RhinoEndAnalysisModeId,
        EndAnalysisSettings.GetCurrentState,
        static state => (EndAnalysisSettings.OpenStarts, EndAnalysisSettings.OpenEnds, EndAnalysisSettings.ClosedSeams, EndAnalysisSettings.PolycurveJoints, EndAnalysisSettings.Color) =
            (state.OpenStarts, state.OpenEnds, state.ClosedSeams, state.PolycurveJoints, state.Color),
        static state => (state.OpenStarts, state.OpenEnds, state.ClosedSeams, state.PolycurveJoints, state.Color.ToArgb()));

    public static AnalysisMode CurvatureGraph { get; } = new(VisualAnalysisMode.RhinoCurvatureGraphAnalysisModeId);
    public static AnalysisMode EdgeContinuity { get; } = new(VisualAnalysisMode.RhinoEdgeContinuityAlalysisModeId);

    public static IO<AnalysisMode> Register<TMode>() where TMode : VisualAnalysisMode, new()
        => Calls.Of(static () => VisualAnalysisMode.Register(typeof(TMode))).Map(static mode => new AnalysisMode(mode.Id)).OnMainThread;

    // --- [OBJECTS]

    public IO<AnalysisChange> Set(RhinoDoc doc, ObjectTarget target, Func<RhinoObject, bool> enabled, Redraw redraw)
        => (from mode in Calls.Of(() => VisualAnalysisMode.Find(Id))
            from found in target switch {
                ObjectTarget.Ids { Values: var ids } => IO.lift(() => ids.Distinct()
                    .Map(id => (Id: id, Object: Optional(doc.Objects.FindId(id)).Filter(static held => !held.IsDeleted))).Strict()),
                _ => target.In(doc).Map(static objects => toSeq(objects.DistinctBy(static obj => obj.Id)).Map(static obj => (obj.Id, Object: Some(obj))).Strict()),
            }
            let switched = IO.lift(() => found.Fold(new AnalysisChange([], [], [], []), (change, row) => row.Object.Match(
                Some: obj => (Wanted: enabled(obj), Shown: obj.InVisualAnalysisMode(mode)) switch {
                    var (wanted, shown) when wanted == shown => change with { Unchanged = change.Unchanged.Add(row.Id) },
                    var (wanted, _) when (!wanted || mode.ObjectSupportsAnalysisMode(obj)) && obj.EnableVisualAnalysisMode(mode, wanted)
                        => change with { Changed = change.Changed.Add(row.Id) },
                    _ => change with { Unsupported = change.Unsupported.Add(row.Id) },
                },
                None: () => change with { Missing = change.Missing.Add(row.Id) })))
            from drawn in redraw is Redraw.Suppressed ? Commits.Drawn(doc, redraw, switched)
                : switched.Bind(change => change.Changed.IsEmpty ? IO.pure(change) : Commits.Drawn(doc, redraw, IO.pure(change)))
            select drawn).OnMainThread;

    public IO<AnalysisChange> Enable(RhinoDoc doc, ObjectTarget target, Redraw redraw, Option<HostEvent<Unit>> changed = default)
        => (from document in IO.lift(() => doc.RuntimeSerialNumber)
            from switched in Scopes.Acquired(Set(doc, target, static _ => true, redraw),
                held => IO.lift(() => RhinoDoc.Live(document).Filter(_ => !held.Changed.IsEmpty))
                    .Bind(open => open.Traverse(live => Set(live, new ObjectTarget.Ids(held.Changed), static _ => false, redraw)).As().Map(unit)).OnMainThread.Uninterrupted)
            let shown = switched.Changed.ToFrozenSet()
            from kept in (DocumentEvents.ObjectReplaced.In(doc).Choose(args => Conversions.Present(shown.Contains(args.Added.Id), unit))
                    + DocumentEvents.ObjectUndeleted.In(doc).Choose(args => Conversions.Present(shown.Contains(args.ObjectId), unit)))
                .PerTurn().Within(_ => Set(doc, new ObjectTarget.Ids(switched.Changed), static _ => true, redraw).Map(unit))
            from followed in changed.Traverse(signal => signal.PerTurn().Within(_ => Commits.Drawn(doc, redraw, unitIO))).As()
            select switched).OnMainThread.BracketFail();

    public IO<Seq<Guid>> Active(RhinoDoc doc)
        => Calls.Of(() => VisualAnalysisMode.Find(Id)).Bind(mode => IO.lift(() => ActiveObjects(doc, mode).Map(static obj => obj.Id).Strict())).OnMainThread;

    public IO<Seq<Guid>> Refresh(RhinoDoc doc, Redraw redraw)
        => Calls.Of(() => VisualAnalysisMode.Find(Id)).Bind(mode => Commits.Drawn(doc, redraw, IO.lift(() => Calls.Each(
            ActiveObjects(doc, mode),
            (obj, index) => Fault.Unless(obj.EnableVisualAnalysisMode(mode, enable: false) && obj.EnableVisualAnalysisMode(mode, enable: true),
                RhinoReason.Declined, obj.Id, index).Map(_ => obj.Id))))).OnMainThread;

    public IO<Unit> AdjustMeshes(RhinoDoc doc) => Calls.Accepted(() => VisualAnalysisMode.AdjustAnalysisMeshes(doc, Id)).OnMainThread;

    private static Seq<RhinoObject> ActiveObjects(RhinoDoc doc, VisualAnalysisMode mode)
        => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true, LockedObjects = true, ReferenceObjects = true }))
            .Filter(obj => obj.InVisualAnalysisMode(mode))
            .Strict();
}

public sealed record AnalysisMode<TSettings> : AnalysisMode where TSettings : class {
    public Preference<TSettings> Settings { get; }

    public AnalysisMode(Guid id, Func<TSettings> read, Action<TSettings> write, Func<TSettings, object> values) : base(id)
        => Settings = Preference.Of(Calls.Of(read).OnMainThread, state => IO.lift(() => write(state)).OnMainThread,
            same: Some<Func<TSettings, TSettings, bool>>((left, right) => values(left).Equals(values(right))));
}
