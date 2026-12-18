using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.ApplicationSettings;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

public closed record SurfaceAnalysis {
    internal const int MaximumIsoBandColors = 10;

    public sealed record Zebra(ZebraAnalysisSettingsState Settings) : SurfaceAnalysis;
    public sealed record Curvature(CurvatureAnalysisSettingsState Settings) : SurfaceAnalysis;
    public sealed record DraftAngle(DraftAngleAnalysisSettingsState Settings) : SurfaceAnalysis;
    public sealed record EnvironmentMap(EmapAnalysisSettingsState Settings) : SurfaceAnalysis;
    public sealed record IsoContours(IsoDrawEffect Effect) : SurfaceAnalysis;

    // --- [PREVIEWS]

    public Fin<Unit> Validate()
        => this switch {
            Zebra or EnvironmentMap => unit,
            Curvature { Settings: var settings } => Conversions.Known(settings.Style).Map(static _ => unit),
            DraftAngle { Settings: var settings } => Fault.Unless(settings.UpDirection.IsValid && !settings.UpDirection.IsZero, RhinoReason.Invalid, settings.UpDirection),
            IsoContours { Effect: var effect } => (
                    Conversions.Known(effect.DrawMode),
                    Fault.Unless(effect.UsedBandColorCount is >= 0 and <= MaximumIsoBandColors, RhinoReason.OutOfRange, effect.UsedBandColorCount),
                    Fault.Unless(effect.DrawMode is IsoDrawMode.None || effect.Frequency > 0, RhinoReason.OutOfRange, effect.Frequency))
                .Apply(static (_, _, _) => unit).As(),
        };

    internal Option<(rhino_preview_kind Kind, rhino_preview_data Data)> NativeRow
        => this switch {
            Zebra { Settings: var settings } => Some((rhino_preview_kind.zebra, new rhino_preview_data {
                zebra = new() {
                    thickness = settings.StripeThickness,
                    stripe = Native.Argb(settings.StripeColor),
                    vertical = settings.VerticalStripes,
                    isocurves = settings.ShowIsoCurves,
                },
            })),
            Curvature { Settings: var settings } => Some((rhino_preview_kind.curvature, new rhino_preview_data {
                curvature = new() {
                    style = (int)settings.Style,
                    gaussian = settings.GaussRange,
                    mean = settings.MeanRange,
                    minimum_radius = settings.MinRadiusRange,
                    maximum_radius = settings.MaxRadiusRange,
                    isocurves = settings.ShowIsoCurves,
                },
            })),
            DraftAngle { Settings: var settings } => Some((rhino_preview_kind.draft_angle, new rhino_preview_data {
                draft_angle = new() {
                    degrees = settings.AngleRange,
                    up = settings.UpDirection,
                    isocurves = settings.ShowIsoCurves,
                },
            })),
            EnvironmentMap or IsoContours => None,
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
                style.Iter(value => state.Style = value);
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

    public static Fin<CurvatureQuantity> QuantityOf(CurvatureAnalysisSettings.CurvatureStyle style) => CurvatureQuantity.FromSettings(style);

    [UseDelegateFromConstructor]
    private partial Fin<CurvatureAnalysisSettingsState> Calculate(Seq<Mesh> meshes, CurvatureAnalysisSettingsState state);
}
