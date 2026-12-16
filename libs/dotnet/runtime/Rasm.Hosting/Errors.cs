using System.Globalization;
using System.Runtime.InteropServices;

namespace Rasm.Hosting;

// --- [ERRORS] --------------------------------------------------------------------------

public closed record HostingReason(string Message, int Code, Option<Error> Inner = default) : Expected(Message, Code, Inner) {
    public sealed record Refused(string Operation, int Status)
        : HostingReason(string.Create(CultureInfo.InvariantCulture, $"{Operation} refused by the operating system ({Status})"), Status);

    public sealed record Unstarted(string Command, Option<Error> Cause = default) : HostingReason($"{Command} did not start", 0, Cause);

    public sealed record Exited(string Command, int Status)
        : HostingReason(string.Create(CultureInfo.InvariantCulture, $"{Command} exited with a failure status ({Status})"), Status);

    internal static Refused Refusal(string operation) => new(operation, Marshal.GetLastPInvokeError());
}
