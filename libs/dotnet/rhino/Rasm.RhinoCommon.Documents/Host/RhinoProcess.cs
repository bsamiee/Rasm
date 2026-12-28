using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Host;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RhinoProcess(Version Version, int ExeVersion, int SdkVersion, bool IsHeadless, bool IsBatchMode, bool IsUnattended) {
    public static IO<Option<RhinoProcess>> Current
        => IO.lift(static () => HostUtils.RunningInRhino
            ? Some(new RhinoProcess(RhinoApp.Version, RhinoApp.ExeVersion, RhinoApp.SdkVersion, RhinoApp.IsRunningHeadless, RhinoApp.IsRunningBatchMode, RhinoApp.IsRunningUnattended))
            : None);
}
