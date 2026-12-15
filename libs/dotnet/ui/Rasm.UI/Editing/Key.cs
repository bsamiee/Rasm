using System.Globalization;

namespace Rasm.UI.Editing;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Key {
    private const char Prefix = '#';
    private const string Joint = "/";
    private const string Escape = "\\";

    public string Identifier
        => this switch {
            Named { Name: [Prefix, ..] name } => Escaped($"{Prefix}{name}"),
            Named { Name: var name } => Escaped(name),
            Ordinal { Index: var index } => string.Create(CultureInfo.InvariantCulture, $"{Prefix}{index}"),
            Handle => $"{Prefix}handle",
            Path { Segments: var segments } => $"{Prefix}{string.Concat(segments.Map(static segment => $"{Joint}{segment.Identifier}"))}",
        };

    private Seq<Key> Flat
        => this switch {
            Path { Segments: var segments } => segments,
            Named or Ordinal or Handle => [this],
        };

    public Key Under(Key outer) => new Path([outer, this]);

    private static string Escaped(string name)
        => name.Replace(Escape, $"{Escape}{Escape}", StringComparison.Ordinal).Replace(Joint, $"{Escape}{Joint}", StringComparison.Ordinal);

    public sealed record Named(string Name) : Key;

    public sealed record Ordinal(uint Index) : Key;

    public sealed record Handle : Key;

    public sealed record Path(Seq<Key> Segments) : Key {
        public Seq<Key> Segments { get; } = Segments.Bind(static segment => segment.Flat).Strict();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SeqPositions {
    extension(Seq<Key> path) {
        internal Option<int> Position(Key key)
            => path.IndexOf(key) switch {
                >= 0 and var index => Some(index),
                _ => None,
            };
    }
}
