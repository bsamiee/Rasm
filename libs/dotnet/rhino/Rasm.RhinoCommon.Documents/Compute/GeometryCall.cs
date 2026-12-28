using System.Linq.Expressions;
using System.Text.Json;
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
