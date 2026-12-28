using System.Collections.Concurrent;
using System.Collections.Generic;
using System.ComponentModel;
using System.Linq.Expressions;
using System.Reflection;
using System.Text.Json;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Geometry.Intersect;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Request(string Path, Func<int, bool, Fin<(byte[] Json, int Rhino)>> Encode) {
    private static readonly string s_geometry = $"{typeof(Point3d).Namespace}.";
    private static readonly ConcurrentDictionary<Type, Seq<string>> s_answered = new();

    internal Seq<(string Key, string Value)> Parameters { get; init; }

    internal Option<Type> Answer { get; init; }

    internal Func<JsonElement, JsonElement> Own { get; init; } = static answer => answer;

    internal Func<Reply, Option<Error>> Explained { get; init; } = static _ => None;

    internal Option<ScriptLanguage> Language { get; init; }

    internal bool Joins { get; init; }

    internal bool Shortens { get; init; }

    internal int RhinoVersion { get; init; } = ComputeJson.ServerVersion;

    internal ComputeRequirements Needs { get; init; } = new();

    internal Map<string, object> Metadata { get; init; }

    internal string Address(bool several)
        => (Parameters + (several ? Seq((Key: "multiple", Value: "true")) : [])) switch {
            { IsEmpty: true } => Path,
            var parameters => $"{Path}?{string.Join('&', parameters.Map(static held => $"{Uri.EscapeDataString(held.Key)}={Uri.EscapeDataString(held.Value)}"))}",
        };

    internal ComputeRequirements Wanted(int rhino)
        => Needs with {
            RhinoMinimum = int.Max(rhino, RhinoVersion) is > ComputeJson.ServerVersion and var major
                ? Some(Needs.RhinoMinimum.Fold(new Version(major, 0), static (held, stated) => held > stated ? held : stated))
                : Needs.RhinoMinimum,
            Languages = Needs.Languages + Language.ToSeq(),
        };

    internal Request Returning(Seq<string> members)
        => Answer.Map(static type => s_answered.GetOrAdd(type, Projected)).Filter(static names => !names.IsEmpty).Match(
            Some: names => this with { Answer = None, Parameters = Parameters + names.Map(name => (name, string.Join(',', members))).Strict() },
            None: () => Refused(members));

    private static Seq<string> Projected(Type declared) {
        Seq<Type> made = declared.IsSealed
            ? [declared]
            : toSeq(Try.lift(() => declared.Assembly.GetTypes()).Run()
                    .IfFail(static error => error.ToException() is ReflectionTypeLoadException { Types: var loaded } ? [.. loaded.OfType<Type>()] : []))
                .Filter(type => type is { IsPublic: true, IsAbstract: false } && type.IsAssignableTo(declared));
        return made.Choose(static type => Optional(type.FullName).Filter(static name => name.StartsWith(s_geometry, StringComparison.Ordinal)))
            .Map(static name => $"return.{name[s_geometry.Length..]}").Strict();
    }

    internal Request Refused(object subject) => this with { Encode = (_, _) => Fault.Of(RhinoReason.Unsupported, (Path, subject)) };
}

[Description("One question for a Rhino.Compute server: a function of Rhino, a Grasshopper definition or a script")]
public sealed record ComputeCall<T> where T : notnull {
    internal ComputeCall(Request asked, Func<JsonElement, Option<string>, Fin<T>> read) => (Asked, Read) = (asked, read);

    internal Request Asked { get; private init; }

    internal Func<JsonElement, Option<string>, Fin<T>> Read { get; }

    [Description("Rhino version that geometry is written for in both directions. Only a server with this Rhino or a newer one is asked")]
    public int RhinoVersion { get => Asked.RhinoVersion; init => Asked = Asked with { RhinoVersion = value }; }

    [Description("What a server must have before it is asked, beside what the call itself shows")]
    public ComputeRequirements Needs { get => Asked.Needs; init => Asked = Asked with { Needs = value }; }

    [Description("Texts, numbers and truths a metered server writes in its usage log beside the request")]
    public Map<string, object> Metadata { get => Asked.Metadata; init => Asked = Asked with { Metadata = value }; }

    [Description("The same call with its whole answer read as another type. A function with out parameters answers a tuple of its result and each of them")]
    public ComputeCall<TOut> As<TOut>() where TOut : notnull => new(Asked, static (answer, _) => ComputeJson.Read<TOut>(answer));

    [Description("Members of the answer, read on the server, so geometry nobody needs is never sent back: one member, or several as new { mass.Volume, mass.Centroid }")]
    public ComputeCall<TOut> Select<TOut>(Expression<Func<T, TOut>> members) where TOut : notnull
        => members.Body switch {
            MemberExpression { Member: PropertyInfo part, Expression: ParameterExpression } =>
                new(Asked.Returning([part.Name]), (answer, _) => ComputeJson.Read<TOut>(Asked.Own(answer))),
            NewExpression { Constructor: { } made, Arguments: var parts } when parts.All(static part => part is MemberExpression { Member: PropertyInfo, Expression: ParameterExpression }) =>
                new(Asked.Returning(toSeq(parts.OfType<MemberExpression>()).Map(static part => part.Member.Name).Strict()), (answer, _) => ComputeJson.Read<TOut>(made, Asked.Own(answer))),
            var other => new(Asked.Refused(other), static (answer, _) => ComputeJson.Read<TOut>(answer)),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ComputeCall {
    private static readonly ImmutableArray<string?> s_served = [typeof(Point3d).Namespace, typeof(Intersection).Namespace];

    // --- [CALLS]

    [Description("The outermost function or property runs on the server, and its arguments are worked out here when the call is sent. Of(() => VolumeMassProperties.Compute(brep).Volume)")]
    public static ComputeCall<T> Of<T>(Expression<Func<T>> call, [Description("Where a server registered the type, unless under its own name")] Option<string> prefix = default) where T : notnull
        => Called<T>(call.Body, prefix);

    [Description("A function that changes its object and returns nothing answers the changed object. Of<Mesh>(() => mesh.Flip(true, true, true))")]
    public static ComputeCall<T> Of<T>(Expression<Action> call, Option<string> prefix = default) where T : notnull => Called<T>(call.Body, prefix);

    [Description("A route no type here declares, as a server lists it under /sdk")]
    public static ComputeCall<T> Of<T>(string route, params Seq<object> arguments) where T : notnull
        => new(Sent(route.Trim('/'), typeof(T), () => arguments.Map(static argument => Some(argument))), static (answer, _) => ComputeJson.Read<T>(answer));

    [Description("Stored geometry as an argument of Of, sent as it is, which needs no Rhino here. Of(() => archive.As<Brep>().GetVolume())")]
    public static T As<T>(this RhinoArchive archive) where T : CommonObject => archive.ToObject<T>().ThrowIfFail();

    public static IEnumerable<T> As<T>(this IEnumerable<RhinoArchive> archives) where T : CommonObject => archives.Select(static archive => archive.As<T>());

    private static ComputeCall<T> Called<T>(Expression body, Option<string> prefix) where T : notnull {
        Request asked = Requested(body, prefix).IfNone(() => Sent("", typeof(T), static () => Seq<Option<object>>()).Refused(body));
        return new(asked, (answer, _) => ComputeJson.Read<T>(asked.Own(answer)));
    }

    private static Option<Request> Requested(Expression node, Option<string> prefix)
        => node switch {
            UnaryExpression { NodeType: ExpressionType.Convert, Operand: var operand } => Requested(operand, prefix),
            MemberExpression { Member: PropertyInfo part, Expression: { } held } when held switch {
                MethodCallExpression { Method.DeclaringType: var home } => home,
                NewExpression { Constructor.DeclaringType: var home } => home,
                MemberExpression { Member: PropertyInfo { DeclaringType: var home } } => home,
                _ => null,
            } is { Namespace: var space } && s_served.Contains(space) => Requested(held, prefix).Map(asked => asked.Returning([part.Name])),
            MemberExpression { Member: PropertyInfo { GetMethod: { } read }, Expression: var self } => Sent(read, Optional(self).ToSeq(), node.Type, prefix),
            MethodCallExpression { Method: var method, Object: var self, Arguments: var given } => Sent(
                method,
                Optional(self).ToSeq() + toSeq(given.Zip(method.GetParameters()).Where(static row => !row.Second.IsOut).Select(static row => row.First)),
                method.ReturnType == typeof(void) && self is not null ? self.Type : method.ReturnType,
                prefix),
            NewExpression { Constructor: { } made, Arguments: var given } => Sent(made, toSeq(given), node.Type, prefix),
            _ => None,
        };

    private static Request Sent(MethodBase method, Seq<Expression> given, Type answer, Option<string> prefix)
        => Sent(Route(method, prefix), answer, () => given.Traverse(Value).As()) with {
            Own = method is MethodInfo { ReturnType: var returned } && returned != typeof(void) && method.GetParameters().Any(static parameter => parameter.ParameterType.IsByRef)
                ? static all => all is { ValueKind: JsonValueKind.Array } && all.GetArrayLength() > 0 ? all[0] : all
                : static whole => whole,
        };

    private static Request Sent(string route, Type answer, Func<Fin<Seq<Option<object>>>> given)
        => new(route, (version, _) => given()
            .Map(static values => values.Map(static value => value.ValueUnsafe()).ToArray())
            .Bind(values => ComputeJson.Written(values, version).Map(json => (json, ComputeJson.Release(values))))
            .MapFail(error => Fault.Of(RhinoReason.Unwritable, route, inner: error))) {
            Answer = answer,
            Joins = true,
        };

    private static Fin<Option<object>> Value(Expression node)
        => node switch {
            UnaryExpression { NodeType: ExpressionType.Convert, Operand: var operand } when !node.Type.IsValueType && !operand.Type.IsValueType => Value(operand),
            MethodCallExpression { Method: { DeclaringType: var home, IsGenericMethod: true }, Arguments: [var archive] } when home == typeof(ComputeCall) => Value(archive),
            NewArrayExpression { NodeType: ExpressionType.NewArrayInit, Expressions: var items } when !items.Any(static item => item.Type.IsValueType) =>
                toSeq(items).Traverse(Value).As().Map(static values => Some<object>(values.Map(static value => value.ValueUnsafe()).ToArray())),
            _ => Try.lift(() => Optional(Expression.Lambda<Func<object?>>(Expression.Convert(node, typeof(object))).Compile(preferInterpretation: true)())).Run()
                .MapFail(error => Fault.Of(RhinoReason.Unwritable, node.ToString(), inner: error)),
        };

    // --- [ROUTES]

    internal static string Prefix(Type? operations, Option<string> stated) => stated.IfNone(() => operations?.FullName ?? "").Replace('.', '/').Trim('/');

    private static string Route(MethodBase method, Option<string> prefix) {
        Seq<string> types = method is ConstructorInfo
            ? []
            : (method.IsStatic ? [] : Optional(method.DeclaringType).ToSeq()).Map(static type => type.Name)
                + toSeq(method.GetParameters()).Map(static parameter => parameter.ParameterType switch {
                    { Name: "JObject" } => "jsonobject",
                    { GenericTypeArguments: [var item, ..] } many when many.Name.StartsWith(nameof(IEnumerable<>), StringComparison.Ordinal) => $"{item.Name}Array",
                    var type => type.Name,
                }).Map(static name => name.Replace("&", "", StringComparison.Ordinal).Replace("[]", "Array", StringComparison.Ordinal)
                    .Replace(nameof(Int32), "Int", StringComparison.Ordinal).Replace(nameof(Boolean), "Bool", StringComparison.Ordinal));
        string name = method switch {
            ConstructorInfo => "New",
            { IsSpecialName: true, Name: ['g', 'e', 't', '_', .. var property] } => $"Get{property}",
            { IsSpecialName: true, Name: ['s', 'e', 't', '_', .. var property] } => $"Set{property}",
            _ => method.Name,
        };
        return $"{Prefix(method.DeclaringType, prefix)}/{name}{(types.IsEmpty ? "" : $"-{string.Join('_', types)}")}";
    }
}

[Description("Functions a plug-in gives the server it is loaded in. A client reaches one with ComputeCall.Of over the same type")]
public static class ComputeEndpoints {
    public static IO<Seq<(string Prefix, Type Operations)>> Registered
        => IO.lift(static () => Conversions.Rows(HostUtils.GetCustomComputeEndpoints()).Map(static entry => (entry.Item1, entry.Item2)).Strict());

    public static IO<Unit> Register(Type operations, Option<string> prefix = default)
        => from valid in IO.lift(Fault.Unless(operations is { IsPublic: true, IsInterface: false, IsEnum: false, ContainsGenericParameters: false }, RhinoReason.Invalid, operations))
           from rows in Registered
           let folder = ComputeCall.Prefix(operations, prefix)
           from routed in IO.lift(Fault.Unless(folder.Length > 0 && !folder.AsSpan().ContainsAny('?', '#') && Uri.TryCreate(folder, UriKind.Relative, out _), RhinoReason.Unqualified, folder))
           from served in rows.Find(row => string.Equals(row.Prefix, folder, StringComparison.OrdinalIgnoreCase)).Match(
               Some: held => IO.lift(Fault.Unless(held.Operations == operations, RhinoReason.Taken, (folder, operations))),
               None: () => IO.lift(() => HostUtils.RegisterComputeEndpoint(folder, operations)))
           select served;
}
