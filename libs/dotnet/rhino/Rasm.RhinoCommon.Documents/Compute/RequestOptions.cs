using System.Collections.Generic;
using System.Text.Json.Nodes;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union MetadataValue(string, long, double, bool) {
    internal Fin<Unit> Validated(int maxTextLength)
        => this switch {
            string text => Fault.Unless(text.Length <= maxTextLength, RhinoReason.OutOfRange, text.Length),
            long => unit,
            double number => Fault.Unless(double.IsFinite(number), RhinoReason.OutOfRange, number),
            bool => unit,
            null => Fault.Of(RhinoReason.Invalid, typeof(MetadataValue)),
        };

    internal JsonNode? Node
        => this switch {
            string text => JsonValue.Create(text),
            long number => JsonValue.Create(number),
            double number => JsonValue.Create(number),
            bool flag => JsonValue.Create(flag),
            null => null,
        };
}

public sealed record RequestOptions {
    private const int MaxKeys = 16;
    private const int MaxKeyLength = 40;
    private const int MaxValueLength = 500;
    private const int MaxHeaderLength = 4096;

    public Guid CorrelationId { get; }

    public Map<string, MetadataValue> Metadata { get; private init; }

    public Option<TraceLink> Trace { get; private init; }

    public Option<NodaTime.Duration> Timeout { get; private init; }

    private RequestOptions(Guid correlationId) => CorrelationId = correlationId;

    internal string Header
        => new JsonObject(Metadata.AddOrUpdate(nameof(CorrelationId), CorrelationId.ToString()).Pairs.Select(static pair => KeyValuePair.Create(pair.Key, pair.Value.Node)))
            .ToJsonString();

    public static RequestOptions Create(TimeProvider clock) => new(Guid.CreateVersion7(clock.GetUtcNow()));

    public static Fin<RequestOptions> From(
        Guid correlationId, Map<string, MetadataValue> metadata = default, Option<TraceLink> trace = default, Option<NodaTime.Duration> timeout = default)
        => from options in (
                   Fault.Unless(correlationId != Guid.Empty, RhinoReason.Invalid, correlationId),
                   Fault.Unless(metadata.Count < MaxKeys, RhinoReason.OutOfRange, metadata.Count),
                   Calls.Each(toSeq(metadata.Pairs), static (row, index) => (
                           Fault.Unless(row.Key.Length is >= 1 and <= MaxKeyLength, RhinoReason.OutOfRange, row.Key, index),
                           row.Value.Validated(MaxValueLength))
                       .Apply(static (_, _) => unit).As()),
                   timeout.Traverse(static span => Fault.Unless(span > NodaTime.Duration.Zero, RhinoReason.OutOfRange, span)).As())
               .Apply((_, _, _, _) => new RequestOptions(correlationId) { Metadata = metadata, Trace = trace, Timeout = timeout }).As()
           from length in Fault.Unless(options.Header.Length <= MaxHeaderLength, RhinoReason.OutOfRange, options.Header.Length)
           select options;
}
