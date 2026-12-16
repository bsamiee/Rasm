using System.Runtime.InteropServices;

namespace Rasm.Hosting;

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class HostingReason : IFaultReason {
    public static readonly HostingReason Refused = new("refused by the operating system");
    public static readonly HostingReason Unstarted = new("did not start");
    public static readonly HostingReason Exited = new("exited with a failure status");

    public string Message { get; }

    internal static Fault<HostingReason> Refusal => Fault.Of(Refused, Marshal.GetLastPInvokeError());
}
