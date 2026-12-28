using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ComputeEndpoint(string Path, Type Type) {
    internal static IO<Unit> Register(Seq<ComputeEndpoint> endpoints)
        => unless(endpoints.IsEmpty,
            from installed in IO.lift(static () => HostUtils.GetCustomComputeEndpoints().ToLookup(static row => row.Item1, static row => row.Item2, StringComparer.Ordinal))
            from requested in IO.lift(Conversions.Unique(toSeq(endpoints.Distinct()).Strict(), static endpoint => endpoint.Path, StringComparer.Ordinal))
            from free in IO.lift(requested.Traverse(endpoint => Fault.Unless(
                installed[endpoint.Path].All(type => type == endpoint.Type), RhinoReason.Taken, endpoint)).As())
            from registered in IO.lift(() => requested.Filter(endpoint => !installed.Contains(endpoint.Path))
                .Iter(static endpoint => HostUtils.RegisterComputeEndpoint(endpoint.Path, endpoint.Type)))
            select unit).As();
}
