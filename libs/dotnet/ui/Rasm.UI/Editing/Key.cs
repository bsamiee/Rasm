namespace Rasm.UI.Editing;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Key {
    private const char Prefix = '#';
    private const char Seat = '@';
    private const string Joint = "/";
    private const string Escape = "\\";

    public string Identifier
        => this switch {
            Named { Name: var name } => (name is [Prefix, ..] ? $"{Prefix}{name}" : name)
                .Replace(Escape, Escape + Escape, StringComparison.Ordinal)
                .Replace(Joint, Escape + Joint, StringComparison.Ordinal),
            Ordinal { Index: var index } => $"{Prefix}{index}",
            Position { Index: var index } => $"{Prefix}{Seat}{index}",
            Handle => $"{Prefix}handle",
            Path { Segments: var segments } => $"{Prefix}{string.Concat(segments.Map(static segment => Joint + segment.Identifier))}",
        };

    public Key Under(Key outer) => new Path([outer, this]);

    internal Option<int> Place
        => this switch {
            Position { Index: <= int.MaxValue and var index } => Some((int)index),
            Position or Named or Ordinal or Handle or Path => None,
        };

    public bool Within(Key outer)
        => (this, outer) switch {
            (Path inner, Path parent) => inner.Segments.StartsWith(parent.Segments),
            (Path inner, _) => inner.Segments.Head == Some(outer),
            (_, Path { Segments: [] }) => true,
            (_, Path { Segments: [var only] }) => only == this,
            (_, Path) => false,
            _ => this == outer,
        };

    public sealed record Named(string Name) : Key;

    public sealed record Ordinal(uint Index) : Key;

    public sealed record Position(uint Index) : Key;

    public sealed record Handle : Key;

    public sealed record Path(Seq<Key> Segments) : Key {
        public Seq<Key> Segments { get; } = Segments
            .Bind(static segment => segment switch {
                Path { Segments: var inner } => inner,
                Named or Ordinal or Position or Handle => [segment],
            })
            .Strict();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SeqPositions {
    extension(Seq<Key> path) {
        internal Option<int> Position(Key key)
            => path.AsSpan().IndexOf(key) switch {
                >= 0 and var index => Some(index),
                _ => None,
            };

        internal bool StartsWith(Seq<Key> prefix) => path.AsSpan().StartsWith(prefix.AsSpan());
    }
}
