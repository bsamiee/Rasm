using System.Diagnostics;
using System.Globalization;

namespace Rasm.RhinoCommon.Host;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RhinoLease : IDisposable {

    private readonly FileStream _lock;

    internal RhinoLease(string application, string hostKind = "test") {
        string path = Path.Combine(Path.GetTempPath(), "rasm-rhino-host.lock");
        try {
            _lock = new(path, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
        } catch (IOException error) {
            throw new IOException($"Could not reserve Rhino for the {hostKind} host using '{path}'.", error);
        }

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

    internal static void SeedProfile(DirectoryInfo data, int major) {
        string owner = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        string mcNeel = Path.Combine(owner, "McNeel");
        string release = Path.Combine(mcNeel, "Rhinoceros", string.Create(CultureInfo.InvariantCulture, $"{major}.0"));
        string[] seeds = [Path.Combine(mcNeel, "RegInfo.json"), Path.Combine(release, "License Manager"), Path.Combine(release, "keypairs")];
        toSeq(seeds.SelectMany(static source => File.Exists(source) ? [source] : Directory.Exists(source) ? Directory.EnumerateFiles(source, "*", SearchOption.AllDirectories) : [])).Iter(file => {
            FileInfo target = new(Path.Combine(data.FullName, Path.GetRelativePath(owner, file)));
            target.Directory?.Create();
            File.Copy(file, target.FullName);
        });
    }

    public void Dispose() => _lock.Dispose();

    private static int[] Interactive(string executable) {
        Process[] running = Process.GetProcessesByName(Path.GetFileName(executable));
        try {
            return [.. running.Where(process => Try.lift(() => string.Equals(process.MainModule?.FileName, executable, StringComparison.Ordinal)).IfFail(
                error => error.HasException<InvalidOperationException>() && process.HasExited
                    ? false
                    : throw error.ToException())).Select(static process => process.Id)];
        } finally {
            toSeq(running).Iter(static process => process.Dispose());
        }
    }
}
