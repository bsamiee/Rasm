using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.ApplicationSettings;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

public closed record SurfaceAnalysis {
    public sealed record Zebra(ZebraAnalysisSettingsState Settings) : SurfaceAnalysis;
    public sealed record Curvature(CurvatureAnalysisSettingsState Settings) : SurfaceAnalysis {
        public static IO<Curvature> Fitted(Seq<Mesh> meshes, CurvatureFit fit, Option<CurvatureAnalysisSettings.CurvatureStyle> style = default)
            => fit.Fit(meshes, style).Map(static state => new Curvature(state));
    }

    public sealed record DraftAngle(DraftAngleAnalysisSettingsState Settings) : SurfaceAnalysis;
    public sealed record EnvironmentMap(EmapAnalysisSettingsState Settings) : SurfaceAnalysis;

    // --- [PREVIEWS]

    internal Either<EmapAnalysisSettingsState, (rhino_preview_kind Kind, rhino_preview_data Data)> Row
        => this switch {
            Zebra { Settings: var settings } => (rhino_preview_kind.zebra, new rhino_preview_data {
                zebra = new() {
                    thickness = settings.StripeThickness,
                    stripe = Native.Argb(settings.StripeColor),
                    vertical = settings.VerticalStripes,
                    isocurves = settings.ShowIsoCurves,
                },
            }),
            Curvature { Settings: var settings } => (rhino_preview_kind.curvature, new rhino_preview_data {
                curvature = new() {
                    style = (int)settings.Style,
                    gaussian = settings.GaussRange,
                    mean = settings.MeanRange,
                    minimum_radius = settings.MinRadiusRange,
                    maximum_radius = settings.MaxRadiusRange,
                    isocurves = settings.ShowIsoCurves,
                },
            }),
            DraftAngle { Settings: var settings } => (rhino_preview_kind.draft_angle, new rhino_preview_data {
                draft_angle = new() {
                    degrees = settings.AngleRange,
                    up = settings.UpDirection,
                    isocurves = settings.ShowIsoCurves,
                },
            }),
            EnvironmentMap { Settings: var settings } => settings,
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
        => AnalysisModes.CurvatureColor.Settings.Read.Bind(state => IO.lift(() => {
            style.Iter(value => state.Style = value);
            return Calculate(meshes, state);
        })).OnMainThread;

    [UseDelegateFromConstructor]
    private partial Fin<CurvatureAnalysisSettingsState> Calculate(Seq<Mesh> meshes, CurvatureAnalysisSettingsState state);
}
