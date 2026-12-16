namespace Rasm.Testing;

public sealed class TemporaryFolder : IDisposable {
    public DirectoryInfo Directory { get; } = System.IO.Directory.CreateTempSubdirectory();

    public void Dispose() {
        try {
            Directory.Delete(recursive: true);
        } catch (DirectoryNotFoundException) {
        }
    }
}
