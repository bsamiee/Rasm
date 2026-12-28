namespace Rasm.Testing;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class TemporaryFolder(string? prefix = null) : IDisposable {
    public DirectoryInfo Root { get; } = Directory.CreateTempSubdirectory(prefix);

    public string FullName => Root.FullName;

    public void Dispose() {
        if (Directory.Exists(FullName))
            Directory.Delete(FullName, recursive: true);
    }
}
