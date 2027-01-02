using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using LanguageExt.Traits.Domain;
using Microsoft.Win32.SafeHandles;

namespace Rasm.Processes;

// --- [TYPES] ---------------------------------------------------------------------------

public enum AwakeScope {
    System,
    Display,
}

public sealed record PowerReason : DomainType<PowerReason, string> {
    private const int MaxLength = 128;

    private readonly string _value;

    private PowerReason(string value) => _value = value;

    public static Fin<PowerReason> From(string value)
        => value?.Trim() switch {
            null or "" => new ProcessReason.Invalid(nameof(PowerReason), "must not be blank"),
            { Length: > MaxLength } trimmed => new ProcessReason.Invalid(
                nameof(PowerReason),
                string.Create(CultureInfo.InvariantCulture, $"must be at most {MaxLength} characters ({trimmed.Length})")),
            var trimmed when trimmed.Any(char.IsControl) => new ProcessReason.Invalid(nameof(PowerReason), "must not contain control characters"),
            var trimmed => new PowerReason(trimmed),
        };

    public string To() => _value;
    public override string ToString() => _value;
}

public closed partial record MachinePower {
    public sealed record Sleep(bool Hibernate = false, bool DisableWakeEvents = false) : MachinePower;
    public sealed record ShutDown(NodaTime.Duration Delay) : MachinePower;

    [SupportedOSPlatform("macos")]
    private sealed class CoreFoundationString : SafeHandle {
        public CoreFoundationString(string text) : base(0, ownsHandle: true) => SetHandle(CFStringCreateWithCharacters(0, text, text.Length));

        public override bool IsInvalid => handle == 0;

        protected override bool ReleaseHandle() {
            CFRelease(handle);
            return true;
        }
    }

    private enum PowerRequestType {
        DisplayRequired,
        SystemRequired,
    }

    [StructLayout(LayoutKind.Sequential)]
    private readonly record struct ReasonContext(uint Version, uint Flags, nint SimpleReasonString, uint Reserved0, uint Reserved1, nint Reserved2);

    private const uint AssertionLevelOn = 255;

    private static readonly NodaTime.Duration s_maxTimer = NodaTime.Duration.FromMilliseconds(uint.MaxValue - 1);

    // --- [ACTIONS]

    public IO<Unit> RunWith(TimeProvider time)
        => this switch {
            Sleep sleep when OperatingSystem.IsWindows() => SuspendedWindows(sleep),
            Sleep { DisableWakeEvents: true } => IO.fail<Unit>(new ProcessReason.Unsupported(nameof(Sleep.DisableWakeEvents))),
            Sleep sleep when OperatingSystem.IsLinux() => RunCommand("systemctl", sleep.Hibernate ? "hibernate" : "suspend"),
            Sleep { Hibernate: true } => IO.fail<Unit>(new ProcessReason.Unsupported(nameof(Sleep.Hibernate))),
            Sleep when OperatingSystem.IsMacOS() => SuspendedDarwin(),
            Sleep => IO.fail<Unit>(new ProcessReason.Unsupported(nameof(Sleep))),
            ShutDown { Delay: var delay } => PowerOffAfter(time, delay),
        };

    public static IO<T> Awake<T>(string reason, IO<T> body, AwakeScope scope = AwakeScope.System)
        => IO.lift(PowerReason.From(reason)).Bind(valid => Awake(valid, body, scope));

    public static IO<T> Awake<T>(PowerReason reason, IO<T> body, AwakeScope scope = AwakeScope.System)
        => !Enum.IsDefined(scope) ? IO.fail<T>(new ProcessReason.Invalid(nameof(scope), "must name a supported power assertion"))
            : OperatingSystem.IsMacOS() ? Asserted(reason.To(), scope, body)
            : OperatingSystem.IsWindows() ? Requested(reason.To(), scope, body)
            : OperatingSystem.IsLinux() ? Inhibited(reason.To(), scope, body)
            : IO.fail<T>(new ProcessReason.Unsupported(scope switch {
                AwakeScope.System => "System idle inhibition",
                AwakeScope.Display => "Display idle inhibition",
            }));

    private static IO<Unit> PowerOff()
        => OperatingSystem.IsMacOS() ? RunCommand("osascript", "-e", """tell application "System Events" to shut down""")
            : OperatingSystem.IsWindows() ? RunCommand("shutdown", "/s", "/t", "0")
            : OperatingSystem.IsLinux() ? RunCommand("systemctl", "poweroff")
            : IO.fail<Unit>(new ProcessReason.Unsupported("System shutdown"));

    private static IO<Unit> PowerOffAfter(TimeProvider time, NodaTime.Duration delay)
        => IO.lift(guard<Error>(delay >= NodaTime.Duration.Zero,
                () => new ProcessReason.Invalid(nameof(ShutDown.Delay), string.Create(CultureInfo.InvariantCulture, $"must be non-negative ({delay})"))).ToFin())
            >> IO.lift(time.GetTimestamp).Bind(started => Monad.recur(delay, remaining => remaining <= NodaTime.Duration.Zero
                ? IO.pure(Next.Done<NodaTime.Duration, Unit>(unit))
                : IO.liftAsync(environment => Task.Delay(
                        TimeSpan.FromMilliseconds(double.Ceiling(NodaTime.Duration.Min(remaining, s_maxTimer).TotalMilliseconds)), time, environment.Token).ToUnit())
                    .Map(_ => Next.Loop<NodaTime.Duration, Unit>(delay - time.GetElapsedTime(started).ToDuration()))).As())
            >> PowerOff();

    // --- [PROCESSES]

    private static IO<Unit> RunCommand(string command, params string[] arguments)
        => WithChild(command, arguments, Exited);

    private static IO<T> Inhibited<T>(string reason, AwakeScope awake, IO<T> body) {
        string program = AppDomain.CurrentDomain.FriendlyName;
        return awake switch {
            AwakeScope.System => SystemLock("sleep:idle", SystemLock("idle")),
            AwakeScope.Display => WithChild("gnome-session-inhibit", ["--inhibit=idle:suspend", $"--app-id={program}", $"--reason={reason}", "cat"], Lost, body),
        };

        IO<T> SystemLock(string locks, IO<T>? fallback = null)
            => WithChild("systemd-inhibit", [$"--what={locks}", $"--who={program}", $"--why={reason}", "cat"], Lost, body, fallback);

        static Fin<T> Lost(Process process, string output) => Exited(process, output).Bind<T>(_ => new ProcessReason.Unstarted(Command(process.StartInfo)));
    }

    private static IO<T> WithChild<T>(string executable, string[] arguments, Func<Process, string, Fin<T>> exited, IO<T>? held = null, IO<T>? fallback = null)
        => IO.liftVAsync(async environment => {
            ProcessStartInfo start = new(executable, arguments) {
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardError = true,
                RedirectStandardInput = held is not null,
                RedirectStandardOutput = held is not null,
            };
            using CancellationTokenSource reading = CancellationTokenSource.CreateLinkedTokenSource(environment.Token);
            using Process process = Start(start).ThrowIfFail();
            Task termination = process.WaitForExitAsync(reading.Token);
            Task completion = termination;
            Exception? failure = null;
            try {
                Task<string> stderr = process.StandardError.ReadToEndAsync(reading.Token);
                completion = Task.WhenAll(termination, stderr);
                if (held is not null && await ReadyAsync().ConfigureAwait(false)) {
                    using EnvIO scope = EnvIO.New(token: environment.Token, syncContext: environment.SyncContext);
                    using EnvIO cleanup = EnvIO.New(scope.Resources, CancellationToken.None, scope.Source, scope.SyncContext);
                    Task<Fin<T>> work = IO.liftVAsync(() => held.RunAsync(scope)).RunSafeAsync(cleanup).AsTask();
                    bool finished = await Task.WhenAny(work, termination).ConfigureAwait(false) == work;
                    Fin<Unit> canceled = await IO.liftAsync(() => scope.Source.CancelAsync().ToUnit()).RunSafeAsync(cleanup).ConfigureAwait(false);
                    Fin<T> result = await work.ConfigureAwait(false);
                    Fin<Unit> released = Try.lift(scope.DisposeResources).Run();
                    if (finished)
                        return IO.pure((result, canceled, released).Apply(static (value, _, _) => value).As().ThrowIfFail());
                    _ = (canceled, released).Apply(static (_, _) => unit).As().ThrowIfFail();
                } else if (fallback is not null)
                    return fallback;

                await completion.ConfigureAwait(false);
                return IO.pure(exited(process, await stderr.ConfigureAwait(false)).ThrowIfFail());
            } catch (Exception exception) {
                failure = exception;
                throw;
            } finally {
                try {
                    await ReapAsync(process, failure).ConfigureAwait(false);
                } finally {
                    await reading.CancelAsync().ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
                    await completion.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
                }
            }

            async ValueTask<bool> ReadyAsync() {
                try {
                    await process.StandardInput.WriteLineAsync(ReadOnlyMemory<char>.Empty, environment.Token).ConfigureAwait(false);
                    return await process.StandardOutput.ReadLineAsync(environment.Token).ConfigureAwait(false) is "";
                } catch (IOException error) {
                    return fallback is null && !process.HasExited && new ProcessReason.Unstarted(Command(start), Error.New(error)).Throw<bool>();
                }
            }
        }).Flatten();

    private static Fin<Process> Start(ProcessStartInfo command) {
        try {
            return Process.Start(command) switch {
                null => new ProcessReason.Unstarted(Command(command)),
                var process => process,
            };
        } catch (Win32Exception error) {
            return new ProcessReason.Unstarted(Command(command), Error.New(error));
        }
    }

    private static async ValueTask ReapAsync(Process process, Exception? failure) {
        try {
            Fin<Unit> stopped = process.HasExited ? unit : Try.lift(() => process.Kill(entireProcessTree: true)).Run();
            _ = stopped.BindFail(error => process.HasExited ? unit : error).ThrowIfFail();
            await process.WaitForExitAsync(CancellationToken.None).ConfigureAwait(false);
        } catch (Exception cleanup) when (failure is not null) {
            throw new AggregateException(failure, cleanup);
        }
    }

    private static Fin<Unit> Exited(Process process, string output)
        => process.ExitCode is 0 ? unit : new ProcessReason.Exited(Command(process.StartInfo), process.ExitCode, Optional(output));

    private static string Command(ProcessStartInfo command) => string.Join(' ', command.ArgumentList.Prepend(command.FileName));

    // --- [DARWIN]

    [SupportedOSPlatform("macos")]
    private static IO<Unit> SuspendedDarwin()
        => use(
                IO.lift(static Fin<uint> () => IOPMFindPowerManagement(0) switch {
                    0u => new ProcessReason.Refused(nameof(IOPMFindPowerManagement), 0),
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
            ? new ProcessReason.Refused(nameof(CFStringCreateWithCharacters), 0)
            : IOPMAssertionCreateWithName(kind, AssertionLevelOn, name, out uint assertion) switch {
                0 => assertion,
                var status => new ProcessReason.Refused(nameof(IOPMAssertionCreateWithName), status),
            };
    }

    private static Fin<Unit> DarwinStatus(string operation, int status) => status is 0 ? unit : new ProcessReason.Refused(operation, status);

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

    [SupportedOSPlatform("windows")]
    private static IO<Unit> SuspendedWindows(Sleep sleep)
        => IO.lift(Fin<Unit> () => SetSuspendState(sleep.Hibernate, force: false, disableWakeEvent: sleep.DisableWakeEvents)
            ? unit
            : ProcessReason.Refusal(nameof(SetSuspendState)));

    [SupportedOSPlatform("windows")]
    private static IO<T> Requested<T>(string reason, AwakeScope scope, IO<T> body)
        => (from acquired in use(() => OpenRequest(reason), static held => held.Request.Dispose())
            from valid in guard<Error>(!acquired.Request.IsInvalid, () => new ProcessReason.Refused(nameof(PowerCreateRequest), acquired.Status))
            from value in Requested(acquired.Request, PowerRequestType.SystemRequired, scope switch {
                AwakeScope.Display => Requested(acquired.Request, PowerRequestType.DisplayRequired, body),
                AwakeScope.System => body,
            })
            select value).Bracket();

    [SupportedOSPlatform("windows")]
    private static IO<T> Requested<T>(SafeFileHandle request, PowerRequestType type, IO<T> body)
        => use(
                IO.lift(Fin<PowerRequestType> () => PowerSetRequest(request, type) ? type : ProcessReason.Refusal(nameof(PowerSetRequest))),
                active => IO.lift(Fin<Unit> () => PowerClearRequest(request, active) ? unit : ProcessReason.Refusal(nameof(PowerClearRequest))))
            .Bind(_ => body)
            .Bracket();

    [SupportedOSPlatform("windows")]
    private static (SafeFileHandle Request, int Status) OpenRequest(string reason) {
        SafeFileHandle request;
        unsafe {
            fixed (char* text = reason)
                request = PowerCreateRequest(new(Version: 0, Flags: 1, (nint)text, 0, 0, 0));
        }

        return (request, Marshal.GetLastPInvokeError());
    }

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
