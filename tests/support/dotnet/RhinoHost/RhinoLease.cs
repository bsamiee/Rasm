using System.Diagnostics;

namespace Rasm.Rhino.Host;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RhinoLease : IDisposable {

    private readonly FileStream _lock;

    internal RhinoLease(string application, string hostKind = "test") {
        string path = Path.Combine(Path.GetTempPath(), "rasm-rhino-host.lock");
        try
        {
            _lock = new(path, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
        } catch (IOException error)
        {
            throw new IOException($"Could not reserve Rhino for the {hostKind} host using '{path}'.", error);
        }

        try
        {
            Executable = Directory.EnumerateFiles(Path.Combine(application, "Contents", "MacOS")).Single() switch {
                var executable when Interactive(executable) is { Length: > 0 } interactive => throw new InvalidOperationException($"Interactive {executable} is running (PID {string.Join(", ", interactive)}); the {hostKind} host cannot share its Cloud Zoo lease."),
                var executable => executable,
            };
        } catch
        {
            _lock.Dispose();
            throw;
        }
    }

    internal string Executable { get; }

    public void Dispose() => _lock.Dispose();

    private static int[] Interactive(string executable) {
        Process[] running = Process.GetProcessesByName(Path.GetFileName(executable));
        try
        {
            return [.. running.Where(process => Try.lift(() => string.Equals(process.MainModule?.FileName, executable, StringComparison.Ordinal)).Run().Match(
                Succ: static same => same,
                Fail: error => error.HasException<InvalidOperationException>() && process.HasExited
                    ? false
                    : throw error.ToException())).Select(static process => process.Id)];
        } finally
        {
            toSeq(running).Iter(static process => process.Dispose());
        }
    }
}
