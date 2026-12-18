using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Drawings;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed record DrawingProgress(IProgress<double> Target, int Index, int Count) : IProgress<double> {
    public void Report(double value) => Target.Report((Index + double.Clamp(value, 0d, 1d)) / Count);

    internal static Conditions Part(Conditions conditions, int index, int count)
        => conditions with { Progress = conditions.Progress.Map<IProgress<double>>(target => new DrawingProgress(target, index, count)) };

    internal static IO<Unit> Active(CancellationToken token) => IO.lift(() => token.IsCancellationRequested ? Fin.Fail<Unit>(Errors.Cancelled) : unit);

    internal static IO<Unit> Report(Conditions conditions, double fraction, CancellationToken token)
        => IO.lift(() => conditions.Progress.Iter(progress => progress.Report(fraction))) >> Active(token);
}
