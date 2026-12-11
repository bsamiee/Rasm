using System.Diagnostics;

namespace Rasm.Rhino.Host;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RhinoLease : IDisposable {

    private readonly FileStream _lock = new(Path.Combine(Path.GetTempPath(), "rasm-rhino-host.lock"), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);

    internal RhinoLease(string application, string hostKind = "test") {
        try {
            Executable = Directory.EnumerateFiles(Path.Combine(application, "Contents", "MacOS")).Single() switch {
                var executable when Interactive(executable) is { Length: > 0 } interactive => throw new InvalidOperationException($"Interactive {executable} is running (PID {string.Join(", ", interactive)}); the {hostKind} host cannot share its Cloud Zoo lease."),
                var executable => executable,
            };
        } catch {
            _lock.Dispose();
            throw;
        }
    }

    internal string Executable { get; }

    public void Dispose() => _lock.Dispose();

    private static int[] Interactive(string executable) {
        Process[] running = Process.GetProcessesByName(Path.GetFileName(executable));
        try {
            return [.. running.Where(process => string.Equals(process.MainModule?.FileName, executable, StringComparison.Ordinal)).Select(static process => process.Id)];
        } finally {
            foreach (Process process in running)
                process.Dispose();
        }
    }
}
