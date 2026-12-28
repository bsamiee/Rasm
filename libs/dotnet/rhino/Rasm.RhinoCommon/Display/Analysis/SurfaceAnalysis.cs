using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.ApplicationSettings;
using Rhino.Display;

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
