using System.ComponentModel;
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
        => IO.lift(() => this switch {
            Sleep when OperatingSystem.IsWindows() => SetSuspendState(hibernate: false, force: false, disableWakeEvent: false)
                ? IO.pure(unit)
                : IO.fail<Unit>(HostingReason.Refusal(nameof(SetSuspendState))),
            Sleep => OperatingSystem.IsMacOS() ? Execute("pmset", "sleepnow") : Execute("systemctl", "suspend"),
            ShutDown { Delay: var delay } => IO.yieldFor(delay.ToTimeSpan()) >> (
                OperatingSystem.IsMacOS() ? Execute("osascript", "-e", """tell application "System Events" to shut down""")
                : OperatingSystem.IsWindows() ? Execute("shutdown", "/s", "/t", "0")
                : Execute("systemctl", "poweroff")),
        }).Flatten();

    public static IO<T> Awake<T>(string reason, IO<T> body)
        => OperatingSystem.IsMacOS() ? Asserted(reason, body)
            : OperatingSystem.IsWindows() ? Requested(reason, body)
            : (from child in use(Start(new ProcessStartInfo("systemd-inhibit", ["--what=sleep:idle", $"--why={reason}", "cat"]) {
                UseShellExecute = false,
                RedirectStandardInput = true,
                RedirectStandardOutput = true,
            }), static process => IO.lift(() => {
                using (process)
                    process.StandardInput.Dispose();
            }))
               from ready in IO.liftVAsync(async environment => {
                   await child.StandardInput.WriteLineAsync(ReadOnlyMemory<char>.Empty, environment.Token).ConfigureAwait(false);
                   return await child.StandardOutput.ReadLineAsync(environment.Token).ConfigureAwait(false) is not null;
               }).Catch(static error => error.HasException<IOException>(), error => IO.fail<bool>(new HostingReason.Unstarted(Command(child.StartInfo), error)))
               from acquired in ready ? IO.pure(unit) : Exit(child) >> IO.fail<Unit>(new HostingReason.Unstarted(Command(child.StartInfo)))
               from value in body
               select value).Bracket();

    // --- [COMMANDS]

    private static IO<Unit> Execute(string command, params string[] arguments)
        => use(Start(new ProcessStartInfo(command, arguments) { UseShellExecute = false })).Bind(Exit).Bracket();

    private static string Command(ProcessStartInfo command) => string.Join(' ', command.ArgumentList.Prepend(command.FileName));

    private static IO<Process> Start(ProcessStartInfo command)
        => IO.lift(() => {
            command.CreateNoWindow = true;
            return Process.Start(command) switch {
                null => Fin.Fail<Process>(new HostingReason.Unstarted(Command(command))),
                var process => process,
            };
        }).Catch(static error => error.HasException<Win32Exception>(), error => IO.fail<Process>(new HostingReason.Unstarted(Command(command), error)));

    private static IO<Unit> Exit(Process process)
        => from exited in IO.liftAsync(environment => process.WaitForExitAsync(environment.Token).ToUnit())
           let code = process.ExitCode
           from success in guard<Error>(code is 0, () => new HostingReason.Exited(Command(process.StartInfo), code))
           select unit;

    // --- [IOKIT]

    private const uint AssertionLevelOn = 255;

    [SupportedOSPlatform("macos")]
    private static IO<T> Asserted<T>(string reason, IO<T> body)
        => (from kind in Text("PreventUserIdleSystemSleep")
            from name in Text(reason)
            from held in use(
                IO.lift(() => IOPMAssertionCreateWithName(kind, AssertionLevelOn, name, out uint assertion) switch {
                    0 => Fin.Succ(assertion),
                    var status => new HostingReason.Refused(nameof(IOPMAssertionCreateWithName), status),
                }),
                static assertion => IO.lift(() => IOPMAssertionRelease(assertion) switch {
                    0 => Fin.Succ(unit),
                    var status => new HostingReason.Refused(nameof(IOPMAssertionRelease), status),
                }))
            from value in body
            select value).Bracket();

    [SupportedOSPlatform("macos")]
    private static IO<nint> Text(string text)
        => use(
            IO.lift(() => CFStringCreateWithCharacters(0, text, text.Length) switch {
                0 => Fin.Fail<nint>(new HostingReason.Refused($"{nameof(CFStringCreateWithCharacters)}({text})", 0)),
                var made => made,
            }),
            CFRelease);

    [LibraryImport("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", StringMarshalling = StringMarshalling.Utf16)]
    [SupportedOSPlatform("macos")]
    private static partial nint CFStringCreateWithCharacters(nint allocator, string characters, nint length);

    [LibraryImport("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")]
    [SupportedOSPlatform("macos")]
    private static partial void CFRelease(nint value);

    [LibraryImport("/System/Library/Frameworks/IOKit.framework/IOKit")]
    [SupportedOSPlatform("macos")]
    private static partial int IOPMAssertionCreateWithName(nint type, uint level, nint name, out uint assertion);

    [LibraryImport("/System/Library/Frameworks/IOKit.framework/IOKit")]
    [SupportedOSPlatform("macos")]
    private static partial int IOPMAssertionRelease(uint assertion);

    // --- [WINDOWS]

    private const uint PowerRequestContextVersion = 0;
    private const uint PowerRequestContextSimpleString = 1;
    private const int SystemRequired = 1;

    [SupportedOSPlatform("windows")]
    private static IO<T> Requested<T>(string reason, IO<T> body)
        => (from acquired in use(() => {
            unsafe {
                fixed (char* text = reason) {
                    SafeFileHandle request = PowerCreateRequest(new ReasonContext(PowerRequestContextVersion, PowerRequestContextSimpleString, (nint)text));
                    return (Request: request, Status: Marshal.GetLastPInvokeError());
                }
            }
        }, static held => held.Request.Dispose())
            from valid in guard<Error>(!acquired.Request.IsInvalid, () => new HostingReason.Refused(nameof(PowerCreateRequest), acquired.Status))
            from value in use(
                    IO.lift(() => PowerSetRequest(acquired.Request, SystemRequired) switch {
                        true => Fin.Succ(acquired.Request),
                        false => HostingReason.Refusal(nameof(PowerSetRequest)),
                    }),
                    static held => IO.lift(() => PowerClearRequest(held, SystemRequired) switch {
                        true => Fin.Succ(unit),
                        false => HostingReason.Refusal(nameof(PowerClearRequest)),
                    }))
                .Bind(_ => body)
                .Bracket()
            select value).Bracket();

    [StructLayout(LayoutKind.Sequential, Size = 32)]
    private readonly record struct ReasonContext(uint Version, uint Flags, nint SimpleReasonString);

    [LibraryImport("kernel32", SetLastError = true)]
    [SupportedOSPlatform("windows")]
    private static partial SafeFileHandle PowerCreateRequest(in ReasonContext context);

    [LibraryImport("kernel32", SetLastError = true)]
    [SupportedOSPlatform("windows")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool PowerSetRequest(SafeFileHandle request, int type);

    [LibraryImport("kernel32", SetLastError = true)]
    [SupportedOSPlatform("windows")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool PowerClearRequest(SafeFileHandle request, int type);

    [LibraryImport("powrprof", SetLastError = true)]
    [SupportedOSPlatform("windows")]
    [return: MarshalAs(UnmanagedType.U1)]
    private static partial bool SetSuspendState(
        [MarshalAs(UnmanagedType.U1)] bool hibernate, [MarshalAs(UnmanagedType.U1)] bool force, [MarshalAs(UnmanagedType.U1)] bool disableWakeEvent);
}
