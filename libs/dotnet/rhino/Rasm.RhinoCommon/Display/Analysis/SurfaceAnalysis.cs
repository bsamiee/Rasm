using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.ApplicationSettings;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

public closed record SurfaceAnalysis {
    public sealed record Zebra(ZebraAnalysisSettingsState Settings) : SurfaceAnalysis;
    public sealed record Curvature(CurvatureAnalysisSettingsState Settings) : SurfaceAnalysis;
    public sealed record DraftAngle(DraftAngleAnalysisSettingsState Settings) : SurfaceAnalysis;
    public sealed record EnvironmentMap(EmapAnalysisSettingsState Settings) : SurfaceAnalysis;
    public sealed record IsoContours(IsoDrawEffect Effect) : SurfaceAnalysis;

    // --- [PREVIEWS]

    internal IO<T> Preview<T>(
        Func<EmapAnalysisSettingsState, IO<T>> environment, Func<IsoDrawEffect, IO<T>> contours,
        Func<(rhino_preview_kind Kind, rhino_preview_data Data), IO<T>> native)
        => this switch {
            EnvironmentMap map => environment(map.Settings),
            IsoContours { Effect: var effect } => IO.lift((
                    Conversions.Known(effect.DrawMode),
                    Fault.Unless(effect.UsedBandColorCount is >= 0 and <= 10, RhinoReason.OutOfRange, effect.UsedBandColorCount),
                    Fault.Unless(effect.DrawMode is IsoDrawMode.None || effect.Frequency > 0, RhinoReason.OutOfRange, effect.Frequency))
                .Apply((_, _, _) => effect).As()).Bind(contours),
            Zebra { Settings: var settings } => native((rhino_preview_kind.zebra, new() {
                zebra = new() {
                    thickness = settings.StripeThickness,
                    stripe = Native.Argb(settings.StripeColor),
                    vertical = settings.VerticalStripes,
                    isocurves = settings.ShowIsoCurves,
                },
            })),
            Curvature { Settings: var settings } => IO.lift(Conversions.Known(settings.Style)).Bind(style =>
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
            DraftAngle { Settings: var settings } => IO.lift(Fault.Unless(settings.UpDirection.IsValid && !settings.UpDirection.IsZero, RhinoReason.Invalid, settings.UpDirection))
                .Bind(_ => native((rhino_preview_kind.draft_angle, new() {
                    draft_angle = new() { degrees = settings.AngleRange, up = settings.UpDirection, isocurves = settings.ShowIsoCurves },
                }))),
        };
}

[SmartEnum]
public sealed partial class CurvatureFit {
    public static readonly CurvatureFit Auto = new(
        IO.lift(VisualAnalysisMode.CurvatureColorAutoRange).OnMainThread,
        static (meshes, state) => Fault.Unless(CurvatureAnalysisSettings.CalculateCurvatureAutoRange(meshes, ref state), RhinoReason.Declined, meshes.Count).Map(_ => state));

    public static readonly CurvatureFit Max = new(
        IO.lift(VisualAnalysisMode.CurvatureColorMaxRange).OnMainThread,
        static (meshes, state) => Fault.Unless(CurvatureAnalysisSettings.CalculateCurvatureMaxRange(meshes, state), RhinoReason.Declined, meshes.Count).Map(_ => state));

    public IO<Unit> Adjust { get; }

    public IO<CurvatureAnalysisSettingsState> Fit(Seq<Mesh> meshes, Option<CurvatureAnalysisSettings.CurvatureStyle> style = default)
        => IO.lift(Fault.Unless(!meshes.IsEmpty, RhinoReason.Missing, nameof(meshes))
                .Bind(_ => style.Traverse(static value => Conversions.Known(value)).As()))
            .Bind(_ => AnalysisMode.CurvatureColor.Settings.Read)
            .Bind(state => IO.lift(() => {
                state.Style = style.IfNone(state.Style);
                return Calculate(meshes, state);
            })).OnMainThread;

    public static IO<Seq<Mesh>> Meshes(Brep brep, Option<CurvatureAnalysisSettingsState> state = default, Option<MeshingParameters> meshing = default)
        => Calls.OnGeometry([brep],
            state.Match(Some: IO.pure, None: static () => AnalysisMode.CurvatureColor.Settings.Read)
                .Bind(resolved => Scopes.Acquired(Calls.Many(() => meshing.Match(
                    Some: active => Brep.CreateCurvatureAnalysisMesh(brep, resolved, active),
                    None: () => {
                        using MeshingParameters fallback = MeshingParameters.DefaultAnalysisMesh;
                        return Brep.CreateCurvatureAnalysisMesh(brep, resolved, fallback);
                    })))));

    [UseDelegateFromConstructor]
    private partial Fin<CurvatureAnalysisSettingsState> Calculate(Seq<Mesh> meshes, CurvatureAnalysisSettingsState state);
}
