using Rasm.RhinoCommon.Documents.Host;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ComputeEndpoints {
    public static IO<Seq<(string Prefix, Type Operations)>> Registered
        => IO.lift(static () => Conversions.Rows(HostUtils.GetCustomComputeEndpoints()).Map(static entry => (entry.Item1, entry.Item2)).Strict());

    public static IO<Unit> Register(string prefix, Type operations)
        => from routed in IO.lift(() => (GeometryCall.Routed(prefix),
                   Fault.Unless(operations is { IsPublic: true, IsInterface: false, IsEnum: false, ContainsGenericParameters: false }, RhinoReason.Invalid, operations))
               .Apply(static (routed, _) => routed)
               .As())
           from rows in Registered
           from served in rows.Find(row => string.Equals(row.Prefix, routed, StringComparison.Ordinal)).Match(
               Some: held => IO.lift(Fault.Unless(held.Operations == operations, RhinoReason.Taken, (prefix, operations))),
               None: () => IO.lift(() => HostUtils.RegisterComputeEndpoint(routed, operations)))
           select served;
}
