using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Microsoft.Win32.SafeHandles;

namespace Rasm.Hosting;

// --- [MODELS] --------------------------------------------------------------------------

public closed partial record MachinePower {
    public sealed record Sleep : MachinePower;

    public sealed record ShutDown(NodaTime.Duration Delay) : MachinePower;

    // --- [ACTIONS]

    public IO<Unit> Run
        => this switch {
            Sleep => OperatingSystem.IsWindows()
                ? Suspended
                : Executed(OperatingSystem.IsMacOS() ? ["pmset", "sleepnow"] : ["systemctl", "suspend"]),
            ShutDown { Delay: var delay } => IO.yieldFor(delay.ToTimeSpan()) >> Executed(
                OperatingSystem.IsMacOS() ? ["osascript", "-e", """tell application "System Events" to shut down"""]
                : OperatingSystem.IsWindows() ? ["shutdown", "/s", "/t", "0"]
                : ["systemctl", "poweroff"]),
        };

    public static IO<T> Awake<T>(string reason, IO<T> body)
        => OperatingSystem.IsMacOS() ? Asserted(reason, body)
            : OperatingSystem.IsWindows() ? Requested(reason, body)
            : use(
                    Started(["systemd-inhibit", "--what=sleep:idle", $"--why={reason}", "--mode=block", "sleep", "infinity"]),
                    static child => IO.lift(() => child.Kill(entireProcessTree: true)) >> IO.lift(child.Dispose))
                .Bind(_ => body)
                .Bracket();

    // --- [COMMANDS]

    private static IO<Unit> Executed(Seq<string> command)
        => (from process in use(Started(command))
            from exited in IO.liftAsync(environment => process.WaitForExitAsync(environment.Token).ToUnit())
            let code = process.ExitCode
            from succeeded in guard<Error>(code is 0, () => Fault.Of(HostingReason.Exited, (Command: string.Join(' ', command), Code: code)))
            select unit).Bracket();

    private static IO<Process> Started(Seq<string> command)
        => IO.lift(() => Optional(Process.Start(new ProcessStartInfo(command[0], command.Tail) { UseShellExecute = false, CreateNoWindow = true }))
            .ToFin(Fault.Of(HostingReason.Unstarted, string.Join(' ', command))));

    // --- [HOLDS]

    [SupportedOSPlatform("macos")]
    private static IO<T> Asserted<T>(string reason, IO<T> body)
        => use(Assertion(reason), static assertion => IO.lift(() => IOPMAssertionRelease(assertion) switch {
            0 => Fin.Succ(unit),
            var code => Fault.Of(HostingReason.Refused, code),
        }))
            .Bind(_ => body)
            .Bracket();

    [SupportedOSPlatform("macos")]
    private static IO<uint> Assertion(string reason)
        => (from kind in Text("PreventUserIdleSystemSleep")
            from name in Text(reason)
            from assertion in IO.lift(() => IOPMAssertionCreateWithName(kind, IOPMAssertionLevel.On, name, out uint held) switch {
                0 => Fin.Succ(held),
                var code => Fault.Of(HostingReason.Refused, code),
            })
            select assertion).Bracket();

    [SupportedOSPlatform("macos")]
    private static IO<nint> Text(string text)
        => use(
            IO.lift(() => CFStringCreateWithCharacters(0, text, text.Length) switch {
                0 => Fin.Fail<nint>(Fault.Of(HostingReason.Refused, text)),
                var made => made,
            }),
            static made => IO.lift(() => CFRelease(made)));

    [SupportedOSPlatform("windows")]
    private static IO<T> Requested<T>(string reason, IO<T> body)
        => (from text in use(IO.lift(() => Marshal.StringToHGlobalUni(reason)), static held => IO.lift(() => Marshal.FreeHGlobal(held)))
            from request in use(IO.lift(() => PowerCreateRequest(new REASON_CONTEXT(Version: 0, POWER_REQUEST_CONTEXT.SIMPLE_STRING, text))))
            from created in IO.lift(() => request.IsInvalid switch {
                true => Fin.Fail<Unit>(HostingReason.Refusal),
                false => unit,
            })
            from held in use(
                IO.lift(() => PowerSetRequest(request, POWER_REQUEST_TYPE.SystemRequired) switch {
                    true => Fin.Succ(request),
                    false => HostingReason.Refusal,
                }),
                static set => IO.lift(() => PowerClearRequest(set, POWER_REQUEST_TYPE.SystemRequired) switch {
                    true => Fin.Succ(unit),
                    false => HostingReason.Refusal,
                }))
            from value in body
            select value).Bracket();

    [SupportedOSPlatform("windows")]
    private static IO<Unit> Suspended
        => IO.lift(static () => SetSuspendState(hibernate: false, force: false, disableWakeEvent: false) switch {
            true => Fin.Succ(unit),
            false => HostingReason.Refusal,
        });

    // --- [NATIVES]

    private enum IOPMAssertionLevel : uint {
        On = 255,
    }

    private enum POWER_REQUEST_CONTEXT : uint {
        SIMPLE_STRING = 1,
    }

    private enum POWER_REQUEST_TYPE {
        SystemRequired = 1,
    }

    private readonly record struct REASON_CONTEXT(uint Version, POWER_REQUEST_CONTEXT Flags, nint SimpleReasonString);

    [LibraryImport("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", StringMarshalling = StringMarshalling.Utf16)]
    [SupportedOSPlatform("macos")]
    private static partial nint CFStringCreateWithCharacters(nint allocator, string characters, nint length);

    [LibraryImport("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")]
    [SupportedOSPlatform("macos")]
    private static partial void CFRelease(nint value);

    [LibraryImport("/System/Library/Frameworks/IOKit.framework/IOKit")]
    [SupportedOSPlatform("macos")]
    private static partial int IOPMAssertionCreateWithName(nint type, IOPMAssertionLevel level, nint name, out uint assertion);

    [LibraryImport("/System/Library/Frameworks/IOKit.framework/IOKit")]
    [SupportedOSPlatform("macos")]
    private static partial int IOPMAssertionRelease(uint assertion);

    [LibraryImport("kernel32", SetLastError = true)]
    [SupportedOSPlatform("windows")]
    private static partial SafeFileHandle PowerCreateRequest(in REASON_CONTEXT context);

    [LibraryImport("kernel32", SetLastError = true)]
    [SupportedOSPlatform("windows")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool PowerSetRequest(SafeFileHandle request, POWER_REQUEST_TYPE type);

    [LibraryImport("kernel32", SetLastError = true)]
    [SupportedOSPlatform("windows")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool PowerClearRequest(SafeFileHandle request, POWER_REQUEST_TYPE type);

    [LibraryImport("powrprof", SetLastError = true)]
    [SupportedOSPlatform("windows")]
    [return: MarshalAs(UnmanagedType.U1)]
    private static partial bool SetSuspendState(
        [MarshalAs(UnmanagedType.U1)] bool hibernate, [MarshalAs(UnmanagedType.U1)] bool force, [MarshalAs(UnmanagedType.U1)] bool disableWakeEvent);
}
