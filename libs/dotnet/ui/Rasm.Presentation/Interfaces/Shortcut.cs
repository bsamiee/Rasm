namespace Rasm.Presentation.Interfaces;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum KeyModifiers { None = 0, Primary = 1, Option = 1 << 1, Shift = 1 << 2, Control = 1 << 3 }

// --- [MODELS] --------------------------------------------------------------------------

public readonly union KeyName(char, ConsoleKey) : IEquatable<KeyName> {
    public static bool operator ==(KeyName left, KeyName right) => left.Equals(right);

    public static bool operator !=(KeyName left, KeyName right) => !left.Equals(right);

    public bool Equals(KeyName other) => Equals(Value, other.Value);

    public override bool Equals([System.Diagnostics.CodeAnalysis.NotNullWhen(true)] object? obj) => obj is KeyName other && Equals(other);

    public override int GetHashCode() => HashCode.Combine(Value);
}

public closed record Shortcut(KeyName Key) {

    // --- [STATE]

    public KeyModifiers Modifiers { get; init; } = KeyModifiers.Primary;

    internal bool Rests => (Modifiers & (KeyModifiers.Primary | KeyModifiers.Control | KeyModifiers.Option)) is KeyModifiers.None;

    // --- [IDENTITY]

    private KeyName Typed => Canonical(Key);

    public virtual bool Equals([System.Diagnostics.CodeAnalysis.NotNullWhen(true)] Shortcut? other)
        => other is not null && EqualityContract == other.EqualityContract && Modifiers == other.Modifiers && Typed == other.Typed;

    public override int GetHashCode() => HashCode.Combine(EqualityContract, Modifiers, Typed);

    internal Seq<(KeyName Key, KeyModifiers Modifiers)> Sequence
        => this switch {
            Pressed { Then: var then } => [(Typed, Modifiers), .. then.ToSeq().Bind(static next => next.Sequence)],
            Held => [(Typed, Modifiers)],
        };

    internal bool Struck(KeyName key, KeyModifiers modifiers) => modifiers == Modifiers && Canonical(key) == Typed;

    internal static KeyName Canonical(KeyName key)
        => key switch {
            '\t' => ConsoleKey.Tab,
            '\r' or '\n' => ConsoleKey.Enter,
            '\u001b' => ConsoleKey.Escape,
            '\b' or '\u007f' => ConsoleKey.Backspace,
            char glyph when char.IsControl(glyph) => key,
            char glyph => char.ToLowerInvariant(glyph),
            ConsoleKey named and ((>= ConsoleKey.D0 and <= ConsoleKey.D9) or (>= ConsoleKey.A and <= ConsoleKey.Z)) => char.ToLowerInvariant((char)named),
            ConsoleKey.Spacebar => ' ',
            ConsoleKey.OemComma => ',',
            ConsoleKey.OemPeriod => '.',
            ConsoleKey.OemMinus => '-',
            ConsoleKey.OemPlus => '=',
            ConsoleKey.Oem1 => ';',
            ConsoleKey.Oem2 => '/',
            ConsoleKey.Oem3 => '`',
            ConsoleKey.Oem4 => '[',
            ConsoleKey.Oem5 => '\\',
            ConsoleKey.Oem6 => ']',
            ConsoleKey.Oem7 => '\'',
            ConsoleKey => key,
        };

    // --- [SIGNS]

    private static readonly Seq<(KeyModifiers Flag, string Sign)> s_modifiers = OperatingSystem.IsMacOS()
        ? [(KeyModifiers.Control, "⌃"), (KeyModifiers.Option, "⌥"), (KeyModifiers.Shift, "⇧"), (KeyModifiers.Primary, "⌘")]
        : [(KeyModifiers.Primary | KeyModifiers.Control, "Ctrl+"), (KeyModifiers.Option, "Alt+"), (KeyModifiers.Shift, "Shift+")];

    internal string Spelled
        => this switch {
            Pressed { Then: var then } => then.Map(next => $"{Chord} {next.Spelled}").IfNone(Chord),
            Held => Chord,
        };

    private string Chord
        => string.Concat(s_modifiers.Filter(sign => (Modifiers & sign.Flag) is not KeyModifiers.None).Map(static sign => sign.Sign))
            + Typed switch {
                ConsoleKey.Escape => Signed("⎋", "Esc"),
                ConsoleKey.Tab => Signed("⇥", "Tab"),
                ConsoleKey.Enter => Signed("↩", "Enter"),
                ConsoleKey.Backspace => Signed("⌫", "Backspace"),
                ConsoleKey.Delete => Signed("⌦", "Del"),
                ConsoleKey.Insert => Signed("⎀", "Insert"),
                ConsoleKey.Home => Signed("↖", "Home"),
                ConsoleKey.End => Signed("↘", "End"),
                ConsoleKey.PageUp => Signed("⇞", "Page up"),
                ConsoleKey.PageDown => Signed("⇟", "Page down"),
                ConsoleKey.LeftArrow => Signed("←", "Left arrow"),
                ConsoleKey.RightArrow => Signed("→", "Right arrow"),
                ConsoleKey.UpArrow => Signed("↑", "Up arrow"),
                ConsoleKey.DownArrow => Signed("↓", "Down arrow"),
                ' ' => Signed("Space", "Spacebar"),
                ',' => Signed(",", "Comma"),
                '.' => Signed(".", "Period"),
                '-' => Signed("-", "Minus sign"),
                char glyph => char.ToString(char.ToUpperInvariant(glyph)),
                ConsoleKey key => key.ToString(),
            };

    private static string Signed(string symbol, string name) => OperatingSystem.IsMacOS() ? symbol : name;

    // --- [CASES]

    public sealed record Pressed(KeyName Key) : Shortcut(Key) {
        public Option<Pressed> Then { get; init; }
    }

    public sealed record Held(KeyName Key) : Shortcut(Key);
}
