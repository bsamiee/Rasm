using Rasm.RhinoCommon.Documents.Host;
using System.Text.Json;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [MODELS] ----------------------------------------------------------------------------

public sealed record ReturnProjection {
    private ReturnProjection(string typeName, Seq<string> properties) => (TypeName, Properties) = (typeName, properties);

    public string TypeName { get; }

    public Seq<string> Properties { get; }

    public (string Key, string Value) Query => ($"return.{TypeName}", string.Join(',', Properties));

    public static Fin<ReturnProjection> From(string typeName, params Seq<string> properties)
        => from named in Fault.Unless(!string.IsNullOrWhiteSpace(typeName), RhinoReason.Unqualified, typeName)
           from present in Fault.Unless(!properties.IsEmpty, RhinoReason.Invalid, typeName)
           from valid in Calls.Each(properties, static (property, index) => Fault.Unless(!string.IsNullOrWhiteSpace(property) && !property.Contains(',', StringComparison.Ordinal), RhinoReason.Unqualified, property, index))
           from unique in Conversions.Unique(properties.Strict(), static property => property, StringComparer.Ordinal)
           select new ReturnProjection(typeName, unique);
}

public sealed record GeometryCall {
    private GeometryCall(string route, Seq<Seq<JsonElement>> rows, Option<ReturnProjection> projection) => (Route, Rows, Projection) = (route, rows, projection);

    public string Route { get; }

    public Seq<Seq<JsonElement>> Rows { get; }

    public Option<ReturnProjection> Projection { get; }

    public static Fin<GeometryCall> Of(string route, Seq<JsonElement> arguments, Option<ReturnProjection> projection = default) => From(route, [arguments], projection);

    public static Fin<GeometryCall> From(string route, Seq<Seq<JsonElement>> rows, Option<ReturnProjection> projection = default)
        => from routed in Routed(route)
           from present in Fault.Unless(!rows.IsEmpty, RhinoReason.Invalid, routed)
           select new GeometryCall(routed, rows.Map(static row => row.Strict()).Strict(), projection);

    internal static Fin<string> Routed(string route)
        => route.Trim().Trim('/') switch {
            { Length: > 0 } trimmed when !trimmed.AsSpan().ContainsAny('?', '#') && Uri.TryCreate(trimmed, UriKind.Relative, out _) => trimmed,
            _ => Fault.Of(RhinoReason.Unqualified, route),
        };
}
