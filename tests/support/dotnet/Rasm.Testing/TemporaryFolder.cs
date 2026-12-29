namespace Rasm.Testing;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class TemporaryFolder(string? prefix = null) : IDisposable {
    public DirectoryInfo Root { get; } = Directory.CreateTempSubdirectory(prefix);

    public void Dispose() {
        if (Directory.Exists(Root.FullName))
            Root.Delete(recursive: true);
    }
}
