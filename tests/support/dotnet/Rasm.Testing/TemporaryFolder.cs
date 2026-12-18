using System.Buffers;

namespace Rasm.Testing;

public sealed class TemporaryFolder : IDisposable {
    private static readonly SearchValues<char> s_invalidFileNameCharacters = SearchValues.Create(Path.GetInvalidFileNameChars());
    private readonly Lock _disposal = new();
    private bool _released;

    public TemporaryFolder(string? prefix = null)
        => FullName = prefix.AsSpan().ContainsAny(s_invalidFileNameCharacters)
            ? throw new ArgumentException("The prefix contains an invalid file name character.", nameof(prefix))
            : Directory.CreateTempSubdirectory(prefix).FullName;

    public string FullName { get; }
    public DirectoryInfo Root => new(FullName);

    public void Dispose() {
        lock (_disposal) {
            if (_released)
                return;

            try {
                Directory.Delete(FullName, recursive: true);
            } catch (DirectoryNotFoundException) when (!Path.Exists(FullName)) {
            }

            _released = true;
        }
    }
}
