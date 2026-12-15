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

public record AnalysisMode(Guid Id);

public sealed record AnalysisMode<TSettings>(Guid Id, Preference<TSettings> Settings) : AnalysisMode(Id) where TSettings : class;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AnalysisModes {

    // --- [MODES]

    public static AnalysisMode<EdgeAnalysisSettingsState> Edge { get; } = new(VisualAnalysisMode.RhinoEdgeAnalysisModeId, Preference.Of(
        IO.lift(EdgeAnalysisSettings.GetCurrentState), static state => IO.lift(() => EdgeAnalysisSettings.UpdateFromState(state))));

    public static AnalysisMode<ZebraAnalysisSettingsState> Zebra { get; } = new(VisualAnalysisMode.RhinoZebraStripeAnalysisModeId, Preference.Of(
        IO.lift(ZebraAnalysisSettings.GetCurrentState), static state => IO.lift(() => ZebraAnalysisSettings.UpdateFromState(state))));

    public static AnalysisMode<EmapAnalysisSettingsState> EnvironmentMap { get; } = new(VisualAnalysisMode.RhinoEmapAnalysisModeId, Preference.Of(
        IO.lift(EmapAnalysisSettings.GetCurrentState), static state => IO.lift(() =>
            (EmapAnalysisSettings.FileName, EmapAnalysisSettings.BlendWithObjectColor, EmapAnalysisSettings.ShowIsoparams) =
            (state.FileName, state.BlendWithObjectColor, state.ShowIsoparams)).Map(static _ => unit)));

    public static AnalysisMode<CurvatureAnalysisSettingsState> CurvatureColor { get; } = new(VisualAnalysisMode.RhinoCurvatureColorAnalyisModeId, Preference.Of(
        IO.lift(CurvatureAnalysisSettings.GetCurrentState), static state => IO.lift(() => CurvatureAnalysisSettings.UpdateFromState(state))));

    public static AnalysisMode<DraftAngleAnalysisSettingsState> DraftAngle { get; } = new(VisualAnalysisMode.RhinoDraftAngleAnalysisModeId, Preference.Of(
        IO.lift(DraftAngleAnalysisSettings.GetCurrentState), static state => IO.lift(() => DraftAngleAnalysisSettings.UpdateFromState(state))));

    public static AnalysisMode<ThicknessAnalysisSettingsState> Thickness { get; } = new(VisualAnalysisMode.RhinoThicknessAnalysisModeId, Preference.Of(
        IO.lift(ThicknessAnalysisSettings.GetCurrentState), static state => IO.lift(() => ThicknessAnalysisSettings.UpdateFromState(state))));

    public static AnalysisMode<DirectionAnalysisSettingsState> Direction { get; } = new(VisualAnalysisMode.RhinoDirectionAnalysisModeId, Preference.Of(
        IO.lift(DirectionAnalysisSettings.GetCurrentState), static state => IO.lift(() =>
            (DirectionAnalysisSettings.Direction, DirectionAnalysisSettings.U, DirectionAnalysisSettings.V, DirectionAnalysisSettings.Color) =
            (state.Direction, state.U, state.V, state.Color)).Map(static _ => unit)));

    public static AnalysisMode<EndAnalysisSettingsState> End { get; } = new(VisualAnalysisMode.RhinoEndAnalysisModeId, Preference.Of(
        IO.lift(EndAnalysisSettings.GetCurrentState), static state => IO.lift(() =>
            (EndAnalysisSettings.OpenStarts, EndAnalysisSettings.OpenEnds, EndAnalysisSettings.ClosedSeams, EndAnalysisSettings.PolycurveJoints, EndAnalysisSettings.Color) =
            (state.OpenStarts, state.OpenEnds, state.ClosedSeams, state.PolycurveJoints, state.Color)).Map(static _ => unit)));

    public static AnalysisMode CurvatureGraph { get; } = new(VisualAnalysisMode.RhinoCurvatureGraphAnalysisModeId);

    public static AnalysisMode EdgeContinuity { get; } = new(VisualAnalysisMode.RhinoEdgeContinuityAlalysisModeId);

    // --- [REGISTRATION]

    public static IO<AnalysisMode> Register<TMode>() where TMode : DefinedAnalysisMode<TMode>, IDefined<AnalysisDefinition>, new()
        => Products.Of(static () => VisualAnalysisMode.Register(typeof(TMode))).Map(static mode => new AnalysisMode(mode.Id));

    // --- [OBJECTS]

    public static IO<Unit> Enable(RhinoDoc doc, AnalysisMode mode, Seq<RhinoObject> objects, bool enabled, Redraw redraw)
        => from found in Products.Of(() => VisualAnalysisMode.Find(mode.Id))
           from shown in Commits.Drawn(doc, redraw, IO.lift(() => Products.Each(objects, (obj, index) =>
               Fault.Unless(obj.EnableVisualAnalysisMode(found, enabled), RhinoReason.Declined, obj.Id, index))))
           select unit;

    public static IO<Seq<Guid>> Refresh(RhinoDoc doc, AnalysisMode mode, Redraw redraw)
        => from found in Products.Of(() => VisualAnalysisMode.Find(mode.Id))
           from refreshed in Commits.Drawn(doc, redraw,
               from shown in IO.lift(() => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true }))
                   .Filter(obj => obj.InVisualAnalysisMode(found))
                   .Strict())
               from toggled in IO.lift(() => Products.Each(shown, (obj, index) => Fault.Unless(
                   obj.EnableVisualAnalysisMode(found, enable: false) && obj.EnableVisualAnalysisMode(found, enable: true), RhinoReason.Declined, obj.Id, index)))
               select shown.Map(static obj => obj.Id).Strict())
           select refreshed;

    public static IO<Unit> AdjustMeshes(RhinoDoc doc, AnalysisMode mode)
        => Products.Accepted(() => VisualAnalysisMode.AdjustAnalysisMeshes(doc, mode.Id));
}
