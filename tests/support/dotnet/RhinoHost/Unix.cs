using System.ComponentModel;
using System.Runtime.InteropServices;

namespace Rasm.RhinoCommon.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class RhinoPlatform {
    internal static partial void EndHostedProcess(int status) => Exit(status);

    private static (Seq<IO<Unit>> Redirect, Seq<IO<Unit>> Reset) Redirected(Seq<(string Name, string Value)> variables)
        => (variables.Bind(static item => Update(item.Name, item.Value, item.Value)),
            variables.Bind(static item => Update(item.Name, Environment.GetEnvironmentVariable(item.Name), Marshal.PtrToStringUTF8(GetNative(item.Name)))).Strict());

    private static Seq<IO<Unit>> Update(string name, string? managed, string? native)
        => Seq(IO.lift(() => Environment.SetEnvironmentVariable(name, managed)), IO.lift(() =>
            (native is null ? Unset(name) : Set(name, native, overwrite: 1)) is 0
                ? unit
                : throw new Win32Exception(Marshal.GetLastPInvokeError(), $"Could not set {name} for the Rhino host profile.")));

    [LibraryImport("libc", EntryPoint = "_exit")]
    private static partial void Exit(int status);

    [LibraryImport("libc", EntryPoint = "getenv", StringMarshalling = StringMarshalling.Utf8)]
    private static partial nint GetNative(string name);

    [LibraryImport("libc", EntryPoint = "setenv", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int Set(string name, string value, int overwrite);

    [LibraryImport("libc", EntryPoint = "unsetenv", StringMarshalling = StringMarshalling.Utf8, SetLastError = true)]
    private static partial int Unset(string name);
}
