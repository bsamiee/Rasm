using System.Buffers;

namespace Rasm.Testing;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class TemporaryFolder(string? prefix = null) : IDisposable {
    private static readonly SearchValues<char> s_reserved = SearchValues.Create([.. """*/:<"?>\|""", .. Enumerable.Sequence('\u0000', '\u001F', '\u0001')]);
    private readonly Lock _gate = new();
    private bool _released;

    public string FullName { get; } = HasReservedCharacters(prefix.AsSpan())
        ? throw new ArgumentException("The prefix contains an invalid file name character.", nameof(prefix))
        : Directory.CreateTempSubdirectory(prefix).FullName;

    public DirectoryInfo Root => new(FullName);

    internal static bool HasReservedCharacters(ReadOnlySpan<char> segment) => segment.ContainsAny(s_reserved);

    public void Dispose() {
        lock (_gate) {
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
