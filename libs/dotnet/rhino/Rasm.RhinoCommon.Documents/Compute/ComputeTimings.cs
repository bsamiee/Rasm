using System.Globalization;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ComputeTimings(Map<string, NodaTime.Duration> Metrics) {
    public Option<NodaTime.Duration> Decode => Metric(nameof(Decode));

    public Option<NodaTime.Duration> Solve => Metric(nameof(Solve));

    public Option<NodaTime.Duration> Encode => Metric(nameof(Encode));

    public Option<NodaTime.Duration> Metric(string name)
        => toSeq(Metrics.Pairs).Filter(pair => string.Equals(pair.Key, name, StringComparison.OrdinalIgnoreCase)).Head.Map(static pair => pair.Value);

    public static Option<ComputeTimings> Parse(Option<string> header)
        => header
            .Map(static text => toSeq(text.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
                .Choose(static entry => entry.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries) switch {
                    [var name, .. var parameters] => toSeq(parameters).Choose(Milliseconds).Head.Map(span => (Name: name, Span: span)),
                    _ => None,
                })
                .Fold(Map<string, NodaTime.Duration>(), static (metrics, row) => metrics.AddOrUpdate(row.Name, row.Span)))
            .Filter(static metrics => !metrics.IsEmpty)
            .Map(static metrics => new ComputeTimings(metrics));

    private static Option<NodaTime.Duration> Milliseconds(string parameter)
        => parameter.Split('=', 2, StringSplitOptions.TrimEntries) switch {
            [var key, var value] when key.Equals("dur", StringComparison.OrdinalIgnoreCase)
                && double.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out double span) && double.IsFinite(span) && span >= 0d
                => NodaTime.Duration.FromMilliseconds(span),
            _ => None,
        };
}
