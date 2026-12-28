using System.Text.Json;

namespace Rasm.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Key {
    public sealed record Named(string Name) : Key((Name is [Prefix, ..] ? $"{Prefix}{Name}" : Name)
        .Replace(Escape, Escape + Escape, StringComparison.Ordinal)
        .Replace(Joint, Escape + Joint, StringComparison.Ordinal)) {
        public string Name { get; } = Name;
    }

    public sealed record Ordinal(uint Index) : Key($"{Prefix}{Index}") {
        public uint Index { get; } = Index;
    }

    public sealed record Position(uint Index) : Key($"{Prefix}{Seat}{Index}") {
        public uint Index { get; } = Index;
    }

    public sealed record Slot(string Name) : Key($"{Prefix}{JsonNamingPolicy.CamelCase.ConvertName(Name)}") {
        public string Name { get; } = Name;
    }

    public sealed record Path(Seq<Key> Segments) : Key($"{Prefix}{string.Concat(Segments.Map(static segment => segment switch {
        Path path => path.Identifier[1..],
        Named or Ordinal or Position or Slot => Joint + segment.Identifier,
    }))}") {
        public Seq<Key> Segments { get; } = Segments.Bind(static segment => segment switch {
            Path { Segments: var inner } => inner,
            Named or Ordinal or Position or Slot => [segment],
        }).Strict();
    }

    private const char Prefix = '#';
    private const char Seat = '@';
    private const string Joint = "/";
    private const string Escape = "\\";

    public string Identifier { get; }

    private protected Key(string identifier) => Identifier = identifier;

    public Key Under(Key outer) => new Path([outer, this]);

    public static Path Composed(params Seq<Key> parts)
        => new(parts.Bind(static part => Seq(new Position(part is Path path ? (uint)path.Segments.Count + 1u : 0u), part)));

    public bool Ends(Seq<Key> path)
        => path.Last == Some(this) || (this is Path target && path.Fold(Some(0), (matched, segment) => matched.Bind(count => segment switch {
            Path nested => target.Segments.AsSpan()[count..].StartsWith(nested.Segments.AsSpan()) ? Some(count + nested.Segments.Count) : None,
            Named or Ordinal or Position or Slot => target.Segments.At(count) == Some(segment) ? Some(count + 1) : None,
        })).Exists(count => count == target.Segments.Count));

    public Key Caption() => new Path([this, new Named(nameof(Caption))]);

    internal Option<int> Place
        => this switch {
            Position { Index: <= int.MaxValue and var index } => Some((int)index),
            Position or Named or Ordinal or Slot or Path => None,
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SeqPositions {
    extension(Seq<Key> path) {
        public Option<int> Position(Key key)
            => path.AsSpan().IndexOf(key) switch {
                >= 0 and var index => Some(index),
                _ => None,
            };

        public bool StartsWith(Seq<Key> prefix) => path.AsSpan().StartsWith(prefix.AsSpan());
    }
}
