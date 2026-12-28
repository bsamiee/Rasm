using Rasm.RhinoCommon.Documents.Host;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ComputeEndpoints {
    public static IO<Seq<(string Prefix, Type Operations)>> Registered
        => IO.lift(static () => Conversions.Rows(HostUtils.GetCustomComputeEndpoints()).Map(static entry => (entry.Item1, entry.Item2)).Strict());

    public static IO<Unit> Register(string prefix, Type operations)
        => IO.lift(() => (GeometryCall.Routed(prefix),
                    Fault.Unless(operations is { IsPublic: true, IsInterface: false, IsEnum: false, ContainsGenericParameters: false }, RhinoReason.Invalid, operations))
                .Apply(static (routed, _) => routed)
                .As())
            .Bind(routed => IO.lift(() => HostUtils.RegisterComputeEndpoint(routed, operations)));
}
