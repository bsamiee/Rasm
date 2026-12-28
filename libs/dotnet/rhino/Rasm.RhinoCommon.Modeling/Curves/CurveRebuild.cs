namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record CurveRebuild {
    public sealed record Points(int Count) : CurveRebuild;

    public sealed record Refit(double Accuracy) : CurveRebuild;

    internal static (SweepRebuild Mode, int Points, double Accuracy) Settings(Option<CurveRebuild> fit)
        => Applied(fit, static () => (SweepRebuild.None, 0, 0d), static count => (SweepRebuild.Rebuild, count, 0d), static accuracy => (SweepRebuild.Refit, 0, accuracy));

    internal static TResult Applied<TResult>(Option<CurveRebuild> fit, Func<TResult> original, Func<int, TResult> rebuild, Func<double, TResult> refit)
        => fit.Match(
            Some: held => held switch {
                Points points => rebuild(points.Count),
                Refit approximate => refit(approximate.Accuracy),
            },
            None: original);
}
