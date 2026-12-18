namespace Rasm.Testing;

public sealed class TemporaryFolder(DirectoryInfo root) : IDisposable {
    public TemporaryFolder() : this(Directory.CreateTempSubdirectory()) { }

    public DirectoryInfo Root { get; } = root;

    public static TemporaryFolder Replacing(string path) {
        new TemporaryFolder(new DirectoryInfo(path)).Dispose();
        return new(Directory.CreateDirectory(path));
    }

    public void Dispose() {
        try {
            Root.Delete(recursive: true);
        } catch (DirectoryNotFoundException) {
        }
    }
}
