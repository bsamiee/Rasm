using System.Collections.Generic;
using System.Linq.Expressions;
using System.Text.Json;
using System.Text.Json.Nodes;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GeometryCall(string Route, params Seq<object> Arguments) {
    public Option<(string Type, Seq<string> Members)> Projection { get; private init; }

    public Fin<GeometryCall> Returning<T>(params Seq<Expression<Func<T, object?>>> members)
        => Calls.Each(members, static (member, index) => member.Body switch {
            MemberExpression held => Fin.Succ(held.Member.Name),
            UnaryExpression { NodeType: ExpressionType.Convert, Operand: MemberExpression held } => Fin.Succ(held.Member.Name),
            var other => Fault.Of(RhinoReason.Unsupported, other.ToString(), index),
        })
            .Bind(names => Fault.Unless(!names.IsEmpty, RhinoReason.Invalid, typeof(T)).Map(_ => this with { Projection = Some((typeof(T).Name, names)) }));

    internal Fin<(int Index, string Route, Option<(string Type, Seq<string> Members)> Projection, JsonElement[] Arguments)> Encoded(int call)
        => (Routed(Route), Calls.Each(Arguments, (argument, index) => ComputeJson.Element(argument)
                .MapFail(error => Fault.Of(RhinoReason.Unwritable, (Route, Argument: index), call, error))))
            .Apply((route, arguments) => (call, route, Projection, arguments.ToArray()))
            .As();

    internal static Fin<string> Routed(string route)
        => route.Trim().Trim('/') switch {
            { Length: > 0 } trimmed when !trimmed.AsSpan().ContainsAny('?', '#') && Uri.TryCreate(trimmed, UriKind.Relative, out _) => trimmed,
            _ => Fault.Of(RhinoReason.Unqualified, route),
        };
}

public sealed record ScriptCall(ScriptLanguage Language, string Script) {
    public Map<string, object> Inputs { get; init; }

    public Seq<string> Outputs { get; init; }

    public Option<int> DataVersion { get; init; }
}

public sealed record ScriptResult(Map<string, JsonElement> Outputs, Option<string> Stdout, Option<string> Stderr, Option<NodaTime.Duration> Elapsed) {
    public Fin<T> Output<T>(string name) where T : notnull => Outputs.Find(name).ToFin(Fault.Of(RhinoReason.Missing, name)).Bind(ComputeJson.Deserialize<T>);
}

public sealed record ScriptFailure(Option<string> Type, Option<string> Message, Option<string> Traceback, Option<string> Stdout, Option<string> Stderr);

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
