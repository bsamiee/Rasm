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
        public Seq<Key> Segments { get; } = Segments.Flattened;

        public Option<int> Matched(Seq<Key> path)
            => path.FoldM(0, (at, segment) => {
                ReadOnlySpan<Key> parts = Parts(in segment);
                return Segments.AsSpan()[at..].StartsWith(parts) ? Some(at + parts.Length) : None;
            }).As();
    }

    private const char Prefix = '#';
    private const char Seat = '@';
    private const string Joint = "/";
    private const string Escape = "\\";

    public string Identifier { get; }

    private protected Key(string identifier) => Identifier = identifier;

    public static Path Composed(params Seq<Key> parts)
        => new(parts.Bind(static part => Seq(new Position(part is Path path ? (uint)path.Segments.Count + 1u : 0u), part)));

    public Key Under(Key outer) => new Path([outer, this]);
    public Key Caption() => new Path([this, new Named(nameof(Caption))]);

    public bool Ends(Seq<Key> path)
        => path.Last == Some(this) || (this is Path target && target.Matched(path) == Some(target.Segments.Count));

    public bool Within(Key outer) => Parts(this).StartsWith(Parts(in outer));

    public bool Intersects(Key other) {
        ReadOnlySpan<Key> left = Parts(this);
        ReadOnlySpan<Key> right = Parts(in other);
        return left.CommonPrefixLength(right) == int.Min(left.Length, right.Length);
    }

    private static ReadOnlySpan<Key> Parts(in Key key) => key is Path path ? path.Segments.AsSpan() : new(in key);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SeqPositions {
    extension(Key key) {
        public Seq<Key> Segments => key is Key.Path path ? path.Segments : Seq(key);
    }

    extension(Seq<Key> path) {
        public Seq<Key> Flattened => path.Bind(static segment => segment.Segments).Strict();

        public Option<int> Position(Key key)
            => path.AsSpan().IndexOf(key) switch {
                >= 0 and var index => Some(index),
                _ => None,
            };

        public bool StartsWith(Seq<Key> prefix) => path.AsSpan().StartsWith(prefix.AsSpan());
    }
}
