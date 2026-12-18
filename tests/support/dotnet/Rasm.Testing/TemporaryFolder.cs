using System.Buffers;

namespace Rasm.Testing;

public sealed class TemporaryFolder(string? prefix = null) : IDisposable {
    private static readonly SearchValues<char> s_reserved = SearchValues.Create([.. """*/:<"?>\|""", .. Enumerable.Sequence('\u0000', '\u001F', '\u0001')]);
    private readonly (string Path, Action Release) _owned = Created(prefix);

    public string FullName => _owned.Path;

    public DirectoryInfo Root => new(FullName);

    internal static bool HasReservedCharacters(ReadOnlySpan<char> segment) => segment.ContainsAny(s_reserved);

    public void Dispose() => _owned.Release();

    internal static (string Path, Action Release) Created(string? prefix = null) {
        string path = HasReservedCharacters(prefix.AsSpan())
            ? throw new ArgumentException("The prefix contains an invalid file name character.", nameof(prefix))
            : Directory.CreateTempSubdirectory(prefix).FullName;
        Lock gate = new();
        bool released = false;
        return (path, Release);

        void Release() {
            lock (gate) {
                if (released)
                    return;

                try {
                    Directory.Delete(path, recursive: true);
                } catch (DirectoryNotFoundException) when (!Path.Exists(path)) {
                }

                released = true;
            }
        }
    }
}
