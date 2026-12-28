using System.ComponentModel;
using System.Runtime.InteropServices;

namespace Rasm.RhinoCommon.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class RhinoPlatform {
    internal static partial void EndHostedProcess(int status) => Exit(status);

    private static void Redirect(string name, string value) {
        Environment.SetEnvironmentVariable(name, value);
        _ = Set(name, value, overwrite: 1) is 0
            ? unit
            : throw new Win32Exception(Marshal.GetLastPInvokeError(), $"Could not set {name} for the Rhino host.");
    }

    [LibraryImport("libc", EntryPoint = "_exit")]
    private static partial void Exit(int status);

    [LibraryImport("libc", EntryPoint = "setenv", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int Set(string name, string value, int overwrite);
}
