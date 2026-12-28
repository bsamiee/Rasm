using System.Globalization;
using System.Runtime.InteropServices;

namespace Rasm.Processes;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ProcessReason(string Message, int Code, Option<Error> Inner = default) : Expected(Message, Code, Inner) {
    public sealed record Invalid(string Parameter, string Detail)
        : ProcessReason($"{Parameter}: {Detail}", 0);

    public sealed record Refused(string Operation, int Status, Option<Error> Cause = default)
        : ProcessReason(string.Create(CultureInfo.InvariantCulture, $"{Operation} refused by the operating system ({Status})"), Status, Cause);

    public sealed record Unsupported(string Operation)
        : ProcessReason($"{Operation} is unavailable on this platform", 0);

    public sealed record Unstarted(string Command, Option<Error> Cause = default) : ProcessReason($"{Command} did not start", 0, Cause);

    public sealed record Exited(string Command, int Status, Option<string> Output = default)
        : ProcessReason(
            Output.Filter(static text => !string.IsNullOrWhiteSpace(text)).Match(
                Some: text => string.Create(CultureInfo.InvariantCulture, $"{Command} exited with a failure status ({Status}): {text.Trim()}"),
                None: () => string.Create(CultureInfo.InvariantCulture, $"{Command} exited with a failure status ({Status})")),
            Status);

    public sealed record MissingProcess(int ProcessId, Option<Error> Cause = default)
        : ProcessReason(string.Create(CultureInfo.InvariantCulture, $"Process {ProcessId} is not running"), 0, Cause);

    internal static Refused Refusal(string operation) => new(operation, Marshal.GetLastPInvokeError());
}
