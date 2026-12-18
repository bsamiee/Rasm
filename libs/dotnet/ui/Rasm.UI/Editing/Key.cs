using System.Runtime.CompilerServices;
using System.Text.Json;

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
            Slot slot => $"{Prefix}{slot.Name}",
            Path { Segments: var segments } => $"{Prefix}{string.Concat(segments.Map(static segment => Joint + segment.Identifier))}",
        };

    public Key Under(Key outer) => new Path([outer, this]);

    internal bool Ends(Seq<Key> path) => new Path(path) == this || path.Last == Some(this);

    public Key Caption => new Path([this, new Named(nameof(Caption))]);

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

    public sealed record Named(string Name) : Key;

    public sealed record Ordinal(uint Index) : Key;

    public sealed record Position(uint Index) : Key;

    public sealed record Slot : Key {
        private Slot([CallerMemberName] string name = "") => Name = JsonNamingPolicy.CamelCase.ConvertName(name);

        internal string Name { get; }
        public static Key Handle { get; } = new Slot();
        internal static Key Edge { get; } = new Slot();
        internal static Key Tools { get; } = new Slot();
        internal static Key Notices { get; } = new Slot();
        internal static Key Question { get; } = new Slot();
        internal static Key Search { get; } = new Slot();
        internal static Key Switches { get; } = new Slot();
        internal static Key Scrim { get; } = new Slot();
        internal static Key Help { get; } = new Slot();
        internal static Key Refusal { get; } = new Slot();
        internal static Key Flight { get; } = new Slot();
        internal static Key Fragment { get; } = new Slot();
        internal static Key Grid { get; } = new Slot();
        internal static Key Guides { get; } = new Slot();
        internal static Key Grips { get; } = new Slot();
        internal static Key Overflow { get; } = new Slot();
    }

    public sealed record Path(Seq<Key> Segments) : Key {
        public Seq<Key> Segments { get; } = Segments
            .Bind(static segment => segment switch {
                Path { Segments: var inner } => inner,
                Named or Ordinal or Position or Slot => [segment],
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
