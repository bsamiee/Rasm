using Rhino;
using Rhino.Runtime;
using Rhino.Runtime.InProcess;

namespace Rasm.Rhino.Host;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RhinoMode {
    Headless = 0,
    Interface = 1,
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RhinoFaults {

    internal static RhinoFaults Current { get; } = new();

    private int _seen;
    private ImmutableArray<Exception> _faults = [];

    internal bool Pending => !_faults.IsEmpty;

    internal void Reported(string source, Exception exception) =>
        ImmutableInterlocked.Update(ref _faults, static (held, raised) => held.Add(raised), new InvalidOperationException(source, exception));

    internal void Check(string phase) {
        Seq<string> logged = Environment.GetEnvironmentVariable("RASM_RHINO_ALERTS") is { } path && File.Exists(path) ? toSeq(File.ReadAllLines(path)) : [];
        Seq<Exception> refused = logged.Skip(Interlocked.Exchange(ref _seen, logged.Count)).Map(static alert => (Exception)new InvalidOperationException(alert));
        Seq<Exception> raised = toSeq(ImmutableInterlocked.InterlockedExchange(ref _faults, [])) + refused;
        if (!raised.IsEmpty)
            throw new AggregateException($"Rhino reported faults {phase}", raised);
    }
}

internal sealed class RhinoStartup {

    private readonly TaskCompletionSource _completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly Lock _sync = new();
    private bool _initialized;
    private bool? _allowed;

    internal bool Ready => _completion.Task.IsCompletedSuccessfully;

    internal void Initialized(bool canSave) {
        lock (_sync) {
            _initialized = true;
            _allowed ??= canSave;
            SignalIfReady();
        }
    }

    internal void LicenseChanged(object? sender, LicenseStateChangedEventArgs args) {
        lock (_sync) {
            bool authorized = args.CallingRhinoCommonAllowed;
            _allowed = authorized;
            if (!authorized && Ready)
                RhinoFaults.Current.Reported(nameof(RhinoApp.LicenseStateChanged), new InvalidOperationException("Rhino no longer permits licensed operations."));
            SignalIfReady();
        }
    }

    internal bool Failed(Exception error) => _completion.TrySetException(error);

    internal Task WaitAsync(TimeSpan timeout, CancellationToken cancellation) =>
        _completion.Task.WaitAsync(timeout, TimeProvider.System, cancellation);

    private void SignalIfReady() {
        if (_initialized && _allowed is true)
            _completion.TrySetResult();
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static partial class RhinoPlatform {

    // --- [CONFIGURATION]

    internal static RhinoMode Mode { get; } = Enum.Parse<RhinoMode>(Option(nameof(RhinoMode)));

    internal static Version SdkBuild { get; } = Version.Parse(Option("RhinoSdkBuild"));

    internal static string Option(string name) =>
        AppContext.GetData(name) as string is { Length: > 0 } value
            ? value
            : throw new InvalidOperationException($"Runtime configuration option '{name}' is required.");

    // --- [PLATFORM]

    internal static partial IDisposable? Prepare(string application, string scratchPrefix, string hostKind);

    internal static partial IDisposable? Reserve(string hostKind);

    internal static partial void RequestWindowedLicense();

    internal static partial void Pump(RhinoCore core, Task work, string hostKind);

    internal static partial void EndHostedProcess(int status);

    internal static partial RhinoDoc? Untitled();

    internal static partial void Close(RhinoDoc doc, string hostKind);
}
