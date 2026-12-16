using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

public record AnalysisMode(Guid Id) {
    public IO<Seq<Guid>> Apply(RhinoDoc doc, Seq<RhinoObject> objects, Func<RhinoObject, bool> enabled, Redraw redraw)
        => Applied(doc, redraw, mode => IO.lift(() => Products.Each(objects, (obj, index) =>
            Fault.Unless(obj.EnableVisualAnalysisMode(mode, enabled(obj)), RhinoReason.Declined, obj.Id, index).Map(_ => obj.Id))));

    public IO<Seq<Guid>> Refresh(RhinoDoc doc, Redraw redraw)
        => Applied(doc, redraw, mode => IO.lift(() => Products.Each(
            Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true })).Filter(obj => obj.InVisualAnalysisMode(mode)),
            (obj, index) => Fault.Unless(obj.EnableVisualAnalysisMode(mode, enable: false) && obj.EnableVisualAnalysisMode(mode, enable: true),
                RhinoReason.Declined, obj.Id, index).Map(_ => obj.Id))));

    public IO<Unit> AdjustMeshes(RhinoDoc doc) => Products.Accepted(() => VisualAnalysisMode.AdjustAnalysisMeshes(doc, Id)).OnMainThread;

    private IO<T> Applied<T>(RhinoDoc doc, Redraw redraw, Func<VisualAnalysisMode, IO<T>> apply)
        => Products.Of(() => VisualAnalysisMode.Find(Id)).Bind(mode => Commits.Drawn(doc, redraw, apply(mode))).OnMainThread;
}

public sealed record AnalysisMode<TSettings> : AnalysisMode where TSettings : class {
    public AnalysisMode(Guid id, Func<TSettings> read, Action<TSettings> write) : base(id)
        => Settings = Preference.Of(Products.Of(read).OnMainThread, state => IO.lift(() => write(state)).OnMainThread);

    public Preference<TSettings> Settings { get; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AnalysisModes {
    public static AnalysisMode<EdgeAnalysisSettingsState> Edge { get; } = new(
        VisualAnalysisMode.RhinoEdgeAnalysisModeId, EdgeAnalysisSettings.GetCurrentState, EdgeAnalysisSettings.UpdateFromState);

    public static AnalysisMode<ZebraAnalysisSettingsState> Zebra { get; } = new(
        VisualAnalysisMode.RhinoZebraStripeAnalysisModeId, ZebraAnalysisSettings.GetCurrentState, ZebraAnalysisSettings.UpdateFromState);

    public static AnalysisMode<CurvatureAnalysisSettingsState> CurvatureColor { get; } = new(
        VisualAnalysisMode.RhinoCurvatureColorAnalyisModeId, CurvatureAnalysisSettings.GetCurrentState, CurvatureAnalysisSettings.UpdateFromState);

    public static AnalysisMode<DraftAngleAnalysisSettingsState> DraftAngle { get; } = new(
        VisualAnalysisMode.RhinoDraftAngleAnalysisModeId, DraftAngleAnalysisSettings.GetCurrentState, DraftAngleAnalysisSettings.UpdateFromState);

    public static AnalysisMode<ThicknessAnalysisSettingsState> Thickness { get; } = new(
        VisualAnalysisMode.RhinoThicknessAnalysisModeId, ThicknessAnalysisSettings.GetCurrentState, ThicknessAnalysisSettings.UpdateFromState);

    public static AnalysisMode<EmapAnalysisSettingsState> EnvironmentMap { get; } = new(
        VisualAnalysisMode.RhinoEmapAnalysisModeId, EmapAnalysisSettings.GetCurrentState, static state =>
            (EmapAnalysisSettings.FileName, EmapAnalysisSettings.BlendWithObjectColor, EmapAnalysisSettings.ShowIsoparams) =
            (state.FileName, state.BlendWithObjectColor, state.ShowIsoparams));

    public static AnalysisMode<DirectionAnalysisSettingsState> Direction { get; } = new(
        VisualAnalysisMode.RhinoDirectionAnalysisModeId, DirectionAnalysisSettings.GetCurrentState, static state =>
            (DirectionAnalysisSettings.Direction, DirectionAnalysisSettings.U, DirectionAnalysisSettings.V, DirectionAnalysisSettings.Color) =
            (state.Direction, state.U, state.V, state.Color));

    public static AnalysisMode<EndAnalysisSettingsState> End { get; } = new(
        VisualAnalysisMode.RhinoEndAnalysisModeId, EndAnalysisSettings.GetCurrentState, static state =>
            (EndAnalysisSettings.OpenStarts, EndAnalysisSettings.OpenEnds, EndAnalysisSettings.ClosedSeams, EndAnalysisSettings.PolycurveJoints, EndAnalysisSettings.Color) =
            (state.OpenStarts, state.OpenEnds, state.ClosedSeams, state.PolycurveJoints, state.Color));

    public static AnalysisMode CurvatureGraph { get; } = new(VisualAnalysisMode.RhinoCurvatureGraphAnalysisModeId);
    public static AnalysisMode EdgeContinuity { get; } = new(VisualAnalysisMode.RhinoEdgeContinuityAlalysisModeId);

    public static IO<AnalysisMode> Register<TMode>() where TMode : DefinedAnalysisMode<TMode>, IDefined<AnalysisDefinition>, new()
        => Products.Of(static () => VisualAnalysisMode.Register(typeof(TMode))).Map(static mode => new AnalysisMode(mode.Id)).OnMainThread;
}
