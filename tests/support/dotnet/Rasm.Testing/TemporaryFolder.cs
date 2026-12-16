namespace Rasm.Testing;

public sealed class TemporaryFolder : IDisposable {
    public DirectoryInfo Root { get; } = Directory.CreateTempSubdirectory();

    public void Dispose() {
        try {
            Root.Delete(recursive: true);
        } catch (DirectoryNotFoundException) {
        }
    }
}
