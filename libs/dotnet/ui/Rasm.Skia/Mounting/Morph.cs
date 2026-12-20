using Rasm.Skia.Styling;

namespace Rasm.Skia.Mounting;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IInterpolated<TSelf> where TSelf : IInterpolated<TSelf> {
    public Option<TSelf> Toward(TSelf to, float progress);

    public float Distance(TSelf to);
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Morph<T>(T From, T To, NodaTime.Duration Start, TimingCurve Curve) where T : IInterpolated<T> {
    private const double Probe = 1d / 256d;

    public NodaTime.Duration Elapsed(NodaTime.Duration now) => NodaTime.Duration.Max(NodaTime.Duration.Zero, now - Start);

    public double Velocity(NodaTime.Duration now)
        => From.Equals(To) ? 0d : Curve.At(now - Start).Map(static sample => sample.Rate).Filter(double.IsFinite).IfNone(0d);

    public T At(NodaTime.Duration now)
        => From.Equals(To) ? To : Curve.At(now - Start).Bind(at => From.Toward(To, (float)at.Progress)).IfNone(To);

    public bool Settled(NodaTime.Duration now) => From.Equals(To) || Curve.Settled(now - Start);

    public Morph<T> Retargeted(T to, NodaTime.Duration now, TimingCurve curve, bool retime = false)
        => To.Equals(to) && !retime ? this : Curve.At(now - Start)
            .Filter(_ => !From.Equals(To))
            .Bind(sample => From.Toward(To, (float)sample.Progress).Map(here => {
                double step = sample.Progress > 0.5d ? -Probe : Probe;
                float remaining = here.Distance(to);
                double velocity = remaining > 0f && double.IsFinite(sample.Rate)
                    ? From.Toward(To, (float)(sample.Progress + step))
                        .Map(ahead => sample.Rate * (remaining - ahead.Distance(to)) / (step * remaining))
                        .Filter(double.IsFinite).IfNone(0d)
                    : 0d;
                return new Morph<T>(here, to, now, curve.WithVelocity(velocity));
            })).IfNone(() => new Morph<T>(To, to, now, curve.WithVelocity(0d)));
}
