using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using LanguageExt.Traits.Domain;
using Microsoft.Win32.SafeHandles;

namespace Rasm.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public enum AwakeScope {
    System,
    Display,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PowerReason : DomainType<PowerReason, string> {
    private const int MaxLength = 128;

    private readonly string _value;

    private PowerReason(string value) => _value = value;

    public static Fin<PowerReason> From(string value)
        => value?.Trim() switch {
            null or "" => new HostingReason.Invalid(nameof(PowerReason), "must not be blank"),
            { Length: > MaxLength } trimmed => new HostingReason.Invalid(
                nameof(PowerReason),
                string.Create(CultureInfo.InvariantCulture, $"must be at most {MaxLength} characters ({trimmed.Length})")),
            var trimmed when trimmed.Any(char.IsControl) => new HostingReason.Invalid(nameof(PowerReason), "must not contain control characters"),
            var trimmed => new PowerReason(trimmed),
        };

    public string To() => _value;

    public override string ToString() => _value;
}

public closed partial record MachinePower {
    private static readonly NodaTime.Duration s_maxTimer = NodaTime.Duration.FromMilliseconds(uint.MaxValue - 1);

    public sealed record Sleep : MachinePower;

    public sealed record ShutDown(NodaTime.Duration Delay) : MachinePower;

    // --- [ACTIONS]

    public IO<Unit> Run => RunWith(TimeProvider.System);

    public IO<Unit> RunWith(TimeProvider time)
        => this switch {
            Sleep => Suspend(),
            ShutDown { Delay: var delay } => PowerOffAfter(time, delay),
        };

    public static IO<T> Awake<T>(string reason, IO<T> body, AwakeScope scope = AwakeScope.System)
        => IO.lift(PowerReason.From(reason)).Bind(valid => Awake(valid, body, scope));

    public static IO<T> Awake<T>(PowerReason reason, IO<T> body, AwakeScope scope = AwakeScope.System)
        => Enum.IsDefined(scope) ? Held(reason.To(), scope, body)
            : IO.fail<T>(new HostingReason.Invalid(nameof(scope), "must name a supported power assertion"));

    private static IO<T> Held<T>(string reason, AwakeScope scope, IO<T> body)
        => OperatingSystem.IsMacOS() ? Asserted(reason, scope, body)
            : OperatingSystem.IsWindows() ? Requested(reason, scope, body)
            : OperatingSystem.IsLinux() ? Inhibited(reason, scope, body)
            : IO.fail<T>(new HostingReason.Unsupported(scope switch {
                AwakeScope.System => "System idle inhibition",
                AwakeScope.Display => "Display idle inhibition",
            }));

    private static IO<Unit> Suspend()
        => OperatingSystem.IsMacOS() ? SuspendedDarwin()
            : OperatingSystem.IsWindows() ? SuspendedWindows()
            : OperatingSystem.IsLinux() ? RunCommand("systemctl", "suspend")
            : IO.fail<Unit>(new HostingReason.Unsupported("System sleep"));

    private static IO<Unit> PowerOff()
        => OperatingSystem.IsMacOS() ? RunCommand("osascript", "-e", """tell application "System Events" to shut down""")
            : OperatingSystem.IsWindows() ? RunCommand("shutdown", "/s", "/t", "0")
            : OperatingSystem.IsLinux() ? RunCommand("systemctl", "poweroff")
            : IO.fail<Unit>(new HostingReason.Unsupported("System shutdown"));

    private static IO<Unit> PowerOffAfter(TimeProvider time, NodaTime.Duration delay)
        => IO.lift(guard<Error>(delay >= NodaTime.Duration.Zero,
                () => new HostingReason.Invalid(nameof(ShutDown.Delay), string.Create(CultureInfo.InvariantCulture, $"must be non-negative ({delay})"))).ToFin())
            >> Wait(time, delay)
            >> PowerOff();

    private static IO<Unit> Wait(TimeProvider time, NodaTime.Duration delay)
        => IO.lift(time.GetTimestamp).Bind(started => Monad.recur(delay, remaining => remaining <= NodaTime.Duration.Zero
            ? IO.pure(Next.Done<NodaTime.Duration, Unit>(unit))
            : IO.liftAsync(environment => Task.Delay(
                    TimeSpan.FromMilliseconds(double.Ceiling(NodaTime.Duration.Min(remaining, s_maxTimer).TotalMilliseconds)), time, environment.Token).ToUnit())
                .Map(_ => Next.Loop<NodaTime.Duration, Unit>(delay - time.GetElapsedTime(started).ToDuration()))).As());

    // --- [PROCESSES]

    private static IO<Unit> RunCommand(string command, params string[] arguments)
        => WithChild<Unit>(new ProcessStartInfo(command, arguments) { CreateNoWindow = true, RedirectStandardError = true },
            static async (process, stderr, environment) => {
                await process.WaitForExitAsync(environment.Token).ConfigureAwait(false);
                return Exited(process, await stderr.ConfigureAwait(false)).ThrowIfFail();
            });

    private static IO<T> Inhibited<T>(string reason, AwakeScope awake, IO<T> body) {
        string program = AppDomain.CurrentDomain.FriendlyName;
        (string File, string[] Arguments) command = awake switch {
            AwakeScope.System => ("systemd-inhibit", ["--what=sleep:idle", $"--who={program}", $"--why={reason}", "cat"]),
            AwakeScope.Display => ("gnome-session-inhibit", ["--inhibit=idle:suspend", $"--app-id={program}", $"--reason={reason}", "cat"]),
        };
        ProcessStartInfo start = new(command.File, command.Arguments) { RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true };
        return WithChild<T>(start, async (process, stderr, environment) => await Ready(process, environment.Token).ConfigureAwait(false)
            ? await WhileInhibited(process, stderr, body, environment).ConfigureAwait(false)
            : await Lost<T>(process, stderr, environment.Token).ConfigureAwait(false));
    }

    private static IO<T> WithChild<T>(ProcessStartInfo start, Func<Process, Task<string>, EnvIO, ValueTask<T>> action)
        => IO.liftVAsync(async environment => {
            using CancellationTokenSource reading = CancellationTokenSource.CreateLinkedTokenSource(environment.Token);
            using Process process = Start(start).ThrowIfFail();
            Task<string> stderr = process.StandardError.ReadToEndAsync(reading.Token);
            try {
                return await action(process, stderr, environment).ConfigureAwait(false);
            } finally {
                try {
                    await Reap(process).ConfigureAwait(false);
                } finally {
                    await reading.CancelAsync().ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
                    await ((Task)stderr).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
                }
            }
        });

    private static async ValueTask<bool> Ready(Process process, CancellationToken token) {
        try {
            await process.StandardInput.WriteLineAsync(ReadOnlyMemory<char>.Empty, token).ConfigureAwait(false);
            return await process.StandardOutput.ReadLineAsync(token).ConfigureAwait(false) is "";
        } catch (IOException error) when (!process.HasExited) {
            Fin<bool> refused = new HostingReason.Unstarted(Command(process.StartInfo), Error.New(error));
            return refused.ThrowIfFail();
        } catch (IOException) {
            return false;
        }
    }

    private static async ValueTask<T> WhileInhibited<T>(Process process, Task<string> stderr, IO<T> body, EnvIO environment) {
        using CancellationTokenSource lifetime = CancellationTokenSource.CreateLinkedTokenSource(environment.Token);
        using EnvIO scope = EnvIO.New(token: lifetime.Token, syncContext: environment.SyncContext);
        Task exited = process.WaitForExitAsync(lifetime.Token);
        Task<T> work = RunBodyAsync();
        try {
            Task completed = await Task.WhenAny(work, exited).ConfigureAwait(false);
            return completed == work
                ? await work.ConfigureAwait(false)
                : await Lost<T>(process, stderr, environment.Token).ConfigureAwait(false);
        } finally {
            await lifetime.CancelAsync().ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
            await Task.WhenAll(work, exited).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        }

        async Task<T> RunBodyAsync() => await body.RunAsync(scope).ConfigureAwait(false);
    }

    private static async ValueTask<T> Lost<T>(Process process, Task<string> stderr, CancellationToken token) {
        await process.WaitForExitAsync(token).ConfigureAwait(false);
        string output = await stderr.ConfigureAwait(false);
        return Exited(process, output).Bind<T>(_ => new HostingReason.Unstarted(Command(process.StartInfo))).ThrowIfFail();
    }

    private static Fin<Process> Start(ProcessStartInfo command) {
        try {
            return Process.Start(command) switch {
                null => new HostingReason.Unstarted(Command(command)),
                var process => process,
            };
        } catch (Win32Exception error) {
            return new HostingReason.Unstarted(Command(command), Error.New(error));
        }
    }

    private static Fin<Unit> Exited(Process process, string output)
        => process.ExitCode is 0 ? unit : new HostingReason.Exited(Command(process.StartInfo), process.ExitCode, Optional(output));

    private static string Command(ProcessStartInfo command) => string.Join(' ', command.ArgumentList.Prepend(command.FileName));

    private static async ValueTask Reap(Process process) {
        Fin<Unit> stopped = process.HasExited ? unit : Try.lift(() => process.Kill(entireProcessTree: true)).Run();
        _ = stopped.BindFail(error => process.HasExited ? unit : error).ThrowIfFail();
        await process.WaitForExitAsync().ConfigureAwait(false);
    }

    // --- [IOKIT]

    [SupportedOSPlatform("macos")]
    private sealed class CoreFoundationString : SafeHandle {
        public CoreFoundationString(string text) : base(0, ownsHandle: true) => SetHandle(CFStringCreateWithCharacters(0, text, text.Length));

        public override bool IsInvalid => handle == 0;

        protected override bool ReleaseHandle() {
            CFRelease(handle);
            return true;
        }
    }

    private const uint AssertionLevelOn = 255;

    [SupportedOSPlatform("macos")]
    private static IO<Unit> SuspendedDarwin()
        => use(
                IO.lift(static Fin<uint> () => IOPMFindPowerManagement(0) switch {
                    0u => new HostingReason.Refused(nameof(IOPMFindPowerManagement), 0),
                    var port => port,
                }),
                static port => IO.lift(() => DarwinStatus(nameof(IOServiceClose), IOServiceClose(port))))
            .Bind(static port => IO.lift(() => DarwinStatus(nameof(IOPMSleepSystem), IOPMSleepSystem(port))))
            .Bracket();

    [SupportedOSPlatform("macos")]
    private static IO<T> Asserted<T>(string reason, AwakeScope scope, IO<T> body)
        => use(IO.lift(() => AcquireAssertion(reason, scope)),
                static id => IO.lift(() => DarwinStatus(nameof(IOPMAssertionRelease), IOPMAssertionRelease(id))))
            .Bind(_ => body)
            .Bracket();

    [SupportedOSPlatform("macos")]
    private static Fin<uint> AcquireAssertion(string reason, AwakeScope scope) {
        using CoreFoundationString kind = new(scope switch {
            AwakeScope.System => "PreventUserIdleSystemSleep",
            AwakeScope.Display => "PreventUserIdleDisplaySleep",
        });
        using CoreFoundationString name = new(reason);
        return kind.IsInvalid || name.IsInvalid
            ? new HostingReason.Refused(nameof(CFStringCreateWithCharacters), 0)
            : IOPMAssertionCreateWithName(kind, AssertionLevelOn, name, out uint assertion) switch {
                0 => assertion,
                var status => new HostingReason.Refused(nameof(IOPMAssertionCreateWithName), status),
            };
    }

    private static Fin<Unit> DarwinStatus(string operation, int status) => status is 0 ? unit : new HostingReason.Refused(operation, status);

    [LibraryImport("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", StringMarshalling = StringMarshalling.Utf16)]
    [SupportedOSPlatform("macos")]
    private static partial nint CFStringCreateWithCharacters(nint allocator, string characters, nint length);

    [LibraryImport("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")]
    [SupportedOSPlatform("macos")]
    private static partial void CFRelease(nint value);

    [LibraryImport("/System/Library/Frameworks/IOKit.framework/IOKit")]
    [SupportedOSPlatform("macos")]
    private static partial uint IOPMFindPowerManagement(uint masterDevicePort);

    [LibraryImport("/System/Library/Frameworks/IOKit.framework/IOKit")]
    [SupportedOSPlatform("macos")]
    private static partial int IOPMSleepSystem(uint fb);

    [LibraryImport("/System/Library/Frameworks/IOKit.framework/IOKit")]
    [SupportedOSPlatform("macos")]
    private static partial int IOServiceClose(uint connect);

    [LibraryImport("/System/Library/Frameworks/IOKit.framework/IOKit")]
    [SupportedOSPlatform("macos")]
    private static partial int IOPMAssertionCreateWithName(CoreFoundationString type, uint level, CoreFoundationString name, out uint assertion);

    [LibraryImport("/System/Library/Frameworks/IOKit.framework/IOKit")]
    [SupportedOSPlatform("macos")]
    private static partial int IOPMAssertionRelease(uint assertion);

    // --- [WINDOWS]

    private const uint PowerRequestContextVersion = 0;
    private const uint PowerRequestContextSimpleString = 1;

    private enum PowerRequestType {
        DisplayRequired,
        SystemRequired,
    }

    [SupportedOSPlatform("windows")]
    private static IO<Unit> SuspendedWindows()
        => IO.lift(static Fin<Unit> () => SetSuspendState(hibernate: false, force: false, disableWakeEvent: false)
            ? unit
            : HostingReason.Refusal(nameof(SetSuspendState)));

    [SupportedOSPlatform("windows")]
    private static IO<T> Requested<T>(string reason, AwakeScope scope, IO<T> body)
        => (from acquired in use(() => OpenRequest(reason), static held => held.Request.Dispose())
            from valid in guard<Error>(!acquired.Request.IsInvalid, () => new HostingReason.Refused(nameof(PowerCreateRequest), acquired.Status))
            from value in Requested(acquired.Request, PowerRequestType.SystemRequired, scope is AwakeScope.Display
                ? Requested(acquired.Request, PowerRequestType.DisplayRequired, body)
                : body)
            select value).Bracket();

    [SupportedOSPlatform("windows")]
    private static unsafe (SafeFileHandle Request, int Status) OpenRequest(string reason) {
        fixed (char* text = reason) {
            SafeFileHandle request = PowerCreateRequest(new ReasonContext(PowerRequestContextVersion, PowerRequestContextSimpleString, (nint)text, 0, 0, 0));
            return (request, Marshal.GetLastPInvokeError());
        }
    }

    [SupportedOSPlatform("windows")]
    private static IO<T> Requested<T>(SafeFileHandle request, PowerRequestType type, IO<T> body)
        => use(
                IO.lift(Fin<PowerRequestType> () => PowerSetRequest(request, type) ? type : HostingReason.Refusal(nameof(PowerSetRequest))),
                active => IO.lift(Fin<Unit> () => PowerClearRequest(request, active) ? unit : HostingReason.Refusal(nameof(PowerClearRequest))))
            .Bind(_ => body)
            .Bracket();

    [StructLayout(LayoutKind.Sequential)]
    private readonly record struct ReasonContext(uint Version, uint Flags, nint SimpleReasonString, uint Reserved0, uint Reserved1, nint Reserved2);

    [LibraryImport("kernel32", SetLastError = true)]
    [SupportedOSPlatform("windows")]
    private static partial SafeFileHandle PowerCreateRequest(in ReasonContext context);

    [LibraryImport("kernel32", SetLastError = true)]
    [SupportedOSPlatform("windows")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool PowerSetRequest(SafeFileHandle request, PowerRequestType type);

    [LibraryImport("kernel32", SetLastError = true)]
    [SupportedOSPlatform("windows")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool PowerClearRequest(SafeFileHandle request, PowerRequestType type);

    [LibraryImport("powrprof", SetLastError = true)]
    [SupportedOSPlatform("windows")]
    [return: MarshalAs(UnmanagedType.U1)]
    private static partial bool SetSuspendState(
        [MarshalAs(UnmanagedType.U1)] bool hibernate, [MarshalAs(UnmanagedType.U1)] bool force, [MarshalAs(UnmanagedType.U1)] bool disableWakeEvent);
}
