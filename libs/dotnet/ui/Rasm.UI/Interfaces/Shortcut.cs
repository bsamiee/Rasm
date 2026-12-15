namespace Rasm.UI.Interfaces;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum KeyModifiers { None = 0, Primary = 1, Option = 2, Shift = 4, Control = 8 }

// --- [MODELS] --------------------------------------------------------------------------

public union KeyName(char, ConsoleKey);

public closed record Shortcut(KeyName Key) {
    private static readonly HashMap<ConsoleKey, (string Symbol, string Name)> s_named = HashMap(
        (ConsoleKey.Escape, ("⎋", "Esc")), (ConsoleKey.Tab, ("⇥", "Tab")), (ConsoleKey.Enter, ("↩", "Enter")), (ConsoleKey.Spacebar, ("Space", "Spacebar")),
        (ConsoleKey.Backspace, ("⌫", "Backspace")), (ConsoleKey.Delete, ("⌦", "Del")), (ConsoleKey.Insert, ("⎀", "Insert")), (ConsoleKey.Home, ("↖", "Home")), (ConsoleKey.End, ("↘", "End")),
        (ConsoleKey.PageUp, ("⇞", "Page up")), (ConsoleKey.PageDown, ("⇟", "Page down")), (ConsoleKey.LeftArrow, ("←", "Left arrow")), (ConsoleKey.RightArrow, ("→", "Right arrow")),
        (ConsoleKey.UpArrow, ("↑", "Up arrow")), (ConsoleKey.DownArrow, ("↓", "Down arrow")), (ConsoleKey.OemComma, (",", "Comma")), (ConsoleKey.OemPeriod, (".", "Period")),
        (ConsoleKey.OemMinus, ("-", "Minus sign")), (ConsoleKey.OemPlus, ("=", "=")), (ConsoleKey.Oem1, (";", ";")), (ConsoleKey.Oem2, ("/", "/")), (ConsoleKey.Oem3, ("`", "`")),
        (ConsoleKey.Oem4, ("[", "[")), (ConsoleKey.Oem5, ("\\", "\\")), (ConsoleKey.Oem6, ("]", "]")), (ConsoleKey.Oem7, ("'", "'")));
    private static readonly Seq<(KeyModifiers Flag, string Sign)> s_signs = OperatingSystem.IsMacOS()
        ? [(KeyModifiers.Control, "⌃"), (KeyModifiers.Option, "⌥"), (KeyModifiers.Shift, "⇧"), (KeyModifiers.Primary, "⌘")]
        : [(KeyModifiers.Primary | KeyModifiers.Control, "Ctrl+"), (KeyModifiers.Option, "Alt+"), (KeyModifiers.Shift, "Shift+")];

    public KeyModifiers Modifiers { get; init; } = KeyModifiers.Primary;

    internal string Spelled
        => this switch {
            Pressed { Then: var then } => then.Map(next => $"{Chord} {next.Spelled}").IfNone(Chord),
            Held => Chord,
        };

    private string Chord
        => string.Concat(s_signs.Filter(sign => (Modifiers & sign.Flag) != KeyModifiers.None).Map(static sign => sign.Sign))
            + Key switch {
                char glyph when char.IsWhiteSpace(glyph) => Signed(ConsoleKey.Spacebar),
                char glyph => char.ToString(char.ToUpperInvariant(glyph)),
                ConsoleKey key => Signed(key),
            };

    private static string Signed(ConsoleKey key)
        => s_named.Find(key).Map(static named => OperatingSystem.IsMacOS() ? named.Symbol : named.Name)
            .IfNone(() => key switch {
                >= ConsoleKey.D0 and <= ConsoleKey.Z => char.ToString((char)key),
                _ => key.ToString(),
            });

    public sealed record Pressed(KeyName Key) : Shortcut(Key) {
        public Option<Pressed> Then { get; init; }
    }

    public sealed record Held(KeyName Key) : Shortcut(Key);
}
