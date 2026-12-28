using Rasm.Skia.Layout;
using Rasm.Typography;

namespace Rasm.Skia.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ModifierConvention {
    public static ModifierConvention Apple { get; } = new() {
        Word = KeyModifiers.Option,
        Line = KeyModifiers.Primary,
        Signs = [(KeyModifiers.Control, "⌃"), (KeyModifiers.Option, "⌥"), (KeyModifiers.Shift, "⇧"), (KeyModifiers.Primary, "⌘")],
        KeySign = static key => key.Canonical switch {
            ConsoleKey.Escape => "⎋",
            ConsoleKey.Tab => "⇥",
            ConsoleKey.Enter => "↩",
            ConsoleKey.Backspace => "⌫",
            ConsoleKey.Delete => "⌦",
            ConsoleKey.Insert => "⎀",
            ConsoleKey.Home => "↖",
            ConsoleKey.End => "↘",
            ConsoleKey.PageUp => "⇞",
            ConsoleKey.PageDown => "⇟",
            ConsoleKey.LeftArrow => "←",
            ConsoleKey.RightArrow => "→",
            ConsoleKey.UpArrow => "↑",
            ConsoleKey.DownArrow => "↓",
            char glyph and not ' ' => char.ToString(char.ToUpperInvariant(glyph)),
            char or ConsoleKey or null => None,
        },
    };

    public static ModifierConvention Standard { get; } = new() {
        ControlIsPrimary = true,
        Word = KeyModifiers.Primary,
        Line = KeyModifiers.None,
        Typing = KeyModifiers.Primary | KeyModifiers.Option,
        Signs = [(KeyModifiers.Primary, "Ctrl+"), (KeyModifiers.Option, "Alt+"), (KeyModifiers.Shift, "Shift+")],
    };

    public bool ControlIsPrimary { get; init; }
    public KeyModifiers Word { get; init; }
    public KeyModifiers Line { get; init; }
    public KeyModifiers Extend { get; init; } = KeyModifiers.Shift;
    public KeyModifiers Bypass { get; init; } = KeyModifiers.Option;
    public KeyModifiers Typing { get; init; }
    public Seq<(KeyModifiers Flag, string Sign)> Signs { get; init => field = value.Strict(); }
    public Func<KeyEquivalent, Option<string>> KeySign { get; init; } = static _ => None;
    public Func<KeyEquivalent, KeyModifiers, Option<InputAction>> Bindings { get; init; } = InputAction.Of;
    public Func<InputAction, bool> Repeats { get; init; } = static act => act.Repeats;

    public static ModifierConvention Current => OperatingSystem.IsMacOS() ? Apple : Standard;

    public KeyModifiers Normalize(KeyModifiers modifiers) {
        KeyModifiers canonical = modifiers.Canonical;
        return ControlIsPrimary && canonical.HasFlag(KeyModifiers.Control)
            ? (canonical & ~KeyModifiers.Control) | KeyModifiers.Primary
            : canonical;
    }

    public bool IsCommand(KeyModifiers modifiers) => Normalize(modifiers).Includes(KeyModifiers.Primary);

    public bool Bypasses(KeyModifiers modifiers) => Normalize(modifiers).Includes(Bypass);

    public bool ExtendsSelection(KeyModifiers modifiers) => Normalize(modifiers).Includes(Extend);

    public string Format(KeyModifiers modifiers) {
        KeyModifiers canonical = Normalize(modifiers);
        return string.Concat(Signs.Filter(sign => canonical.Includes(sign.Flag)).Map(static sign => sign.Sign));
    }

    public Option<(CaretDirection Direction, TextGranularity By, bool Extend)> TextMoveFor(InputAction act, KeyModifiers modifiers) {
        KeyModifiers normalized = Normalize(modifiers);
        return act.Toward.Map(toward => {
            bool horizontal = toward.Along == PhysicalAxis.Horizontal;
            (CaretDirection arrow, CaretDirection reading) = (horizontal, toward.Sign > 0) switch {
                (true, true) => (CaretDirection.Right, CaretDirection.Forward),
                (true, false) => (CaretDirection.Left, CaretDirection.Backward),
                (false, true) => (CaretDirection.Down, CaretDirection.Forward),
                (false, false) => (CaretDirection.Up, CaretDirection.Backward),
            };
            (CaretDirection direction, TextGranularity by) = toward.Granularity.Map(
                step: (arrow, (horizontal, normalized.Includes(Line), normalized.Includes(Word)) switch {
                    (true, true, _) => TextGranularity.Line,
                    (false, true, _) => TextGranularity.Document,
                    (true, false, true) => TextGranularity.Word,
                    (false, false, true) => TextGranularity.Paragraph,
                    (_, false, false) => TextGranularity.Character,
                }),
                page: (arrow, TextGranularity.Page),
                end: (reading, horizontal && !normalized.Includes(KeyModifiers.Primary) ? TextGranularity.Line : TextGranularity.Document));
            return (direction, by, normalized.Includes(Extend));
        });
    }

    internal TextEditCommand.Delete DeleteFor(KeyModifiers modifiers, bool forward) {
        KeyModifiers normalized = Normalize(modifiers);
        return new(forward ? CaretDirection.Forward : CaretDirection.Backward, (normalized.Includes(Line), normalized.Includes(Word)) switch {
            (true, _) => TextGranularity.Line,
            (false, true) => TextGranularity.Word,
            (false, false) => TextGranularity.Character,
        });
    }
}
