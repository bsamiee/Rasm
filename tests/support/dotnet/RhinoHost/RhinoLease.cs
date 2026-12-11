using System.Diagnostics;

namespace Rasm.Rhino.Host;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RhinoLease : IDisposable {

    private readonly FileStream _lock = new(Path.Combine(Path.GetTempPath(), "rasm-rhino-host.lock"), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);

    internal RhinoLease(string application, string hostKind = "test") {
        try {
            Executable = Directory.EnumerateFiles(Path.Combine(application, "Contents", "MacOS")).Single();
            int[] interactive = Interactive(Executable);
            if (interactive.Length > 0)
                throw new InvalidOperationException($"Interactive {Executable} is running (PID {string.Join(", ", interactive)}); the {hostKind} host cannot share its Cloud Zoo lease.");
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
