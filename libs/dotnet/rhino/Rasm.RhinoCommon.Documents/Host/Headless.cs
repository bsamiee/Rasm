using Rasm.RhinoCommon.Documents.Compute;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Host;

// --- [MODELS] ----------------------------------------------------------------------------

public sealed record LocalHostInfo(Version Version, int ExeVersion, int SdkVersion, bool IsHeadless, bool IsBatchMode, bool IsUnattended);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HeadlessHost {
    public static IO<Option<LocalHostInfo>> Current
        => IO.lift(static () => HostUtils.RunningInRhino
            ? Some(new LocalHostInfo(RhinoApp.Version, RhinoApp.ExeVersion, RhinoApp.SdkVersion, RhinoApp.IsRunningHeadless, RhinoApp.IsRunningBatchMode, RhinoApp.IsRunningUnattended))
            : None);

    public static IO<Unit> RegisterEndpoint(string prefix, Type operations)
        => IO.lift(() => (GeometryCall.Routed(prefix),
                    Fault.Unless(operations is { IsPublic: true, IsInterface: false, IsEnum: false, ContainsGenericParameters: false }, RhinoReason.Invalid, operations))
                .Apply(static (routed, _) => routed)
                .As())
            .Bind(routed => IO.lift(() => HostUtils.RegisterComputeEndpoint(routed, operations)));

    public static IO<Seq<(string Prefix, Type Operations)>> CustomEndpoints
        => IO.lift(static () => Conversions.Rows(HostUtils.GetCustomComputeEndpoints()).Map(static entry => (entry.Item1, entry.Item2)).Strict());
}
