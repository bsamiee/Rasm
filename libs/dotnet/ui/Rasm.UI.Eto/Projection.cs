using Eto.Drawing;
using Eto.Forms;
using Rasm.UI.Input;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Eto;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Projection {

    // --- [THEME]

    internal static Fin<Styling.Theme> Themed() {
        Font font = SystemFonts.Default();
        return Styling.Theme.Validated(new Seeds(Tone(SystemColors.WindowBackground), Tone(SystemColors.ControlText), Tone(SystemColors.Highlight)),
            new TextFace { Family = font.FamilyName }, font.Size, toHashMap(Seq<(Token Token, Color Color)>(
                (Token.Canvas, SystemColors.WindowBackground), (Token.CanvasText, SystemColors.ControlText), (Token.GrayText, SystemColors.DisabledText),
                (Token.AccentColor, SystemColors.Highlight), (Token.AccentColorText, SystemColors.HighlightText), (Token.LinkText, SystemColors.LinkText),
                (Token.Highlight, SystemColors.Selection), (Token.HighlightText, SystemColors.SelectionText),
                (Token.ButtonFace, SystemColors.Control), (Token.ButtonText, SystemColors.ControlText),
                (Token.Field, SystemColors.ControlBackground), (Token.FieldText, SystemColors.ControlText))
                .Map(static held => (held.Token, new SKColorF(held.Color.R, held.Color.G, held.Color.B, held.Color.A)))));
    }

    private static Unicolour Tone(Color color) => new(ColourSpace.Rgb, color.R, color.G, color.B, color.A);

    // --- [INPUT]

    internal static Cursor Pointer(CursorShape shape) =>
        Cursors.Cached(shape.Map(
            @default: CursorType.Default, pointer: CursorType.Pointer, text: CursorType.IBeam, crosshair: CursorType.Crosshair, move: CursorType.SizeAll,
            grab: CursorType.Move, grabbing: CursorType.Move, columnResize: CursorType.VerticalSplit, rowResize: CursorType.HorizontalSplit, notAllowed: CursorType.NotAllowed));

    internal static KeyModifiers Modifiers(Keys keys) =>
        new(Primary: (keys & Application.Instance.CommonModifier) is not Keys.None, Alternate: (keys & Application.Instance.AlternateModifier) is not Keys.None, Shift: keys.HasFlag(Keys.Shift));

    internal static SKPoint At(PointF location, SKPoint origin) => new(location.X + origin.X, location.Y + origin.Y);

    internal static Option<InputEvent> Keyed(Option<Mount> mount, KeyEventArgs args) =>
        (args.Key switch {
            >= Keys.A and <= Keys.Z => ConsoleKey.A + (args.Key - Keys.A),
            >= Keys.D0 and <= Keys.D9 => ConsoleKey.D0 + (args.Key - Keys.D0),
            >= Keys.F1 and <= Keys.F12 => ConsoleKey.F1 + (args.Key - Keys.F1),
            >= Keys.F13 and <= Keys.F24 => ConsoleKey.F13 + (args.Key - Keys.F13),
            Keys.Tab => ConsoleKey.Tab,
            Keys.Enter => ConsoleKey.Enter,
            Keys.Escape => ConsoleKey.Escape,
            Keys.Space => ConsoleKey.Spacebar,
            Keys.Backspace => ConsoleKey.Backspace,
            Keys.Delete => ConsoleKey.Delete,
            Keys.Insert => ConsoleKey.Insert,
            Keys.Home => ConsoleKey.Home,
            Keys.End => ConsoleKey.End,
            Keys.PageUp => ConsoleKey.PageUp,
            Keys.PageDown => ConsoleKey.PageDown,
            Keys.Left => ConsoleKey.LeftArrow,
            Keys.Right => ConsoleKey.RightArrow,
            Keys.Up => ConsoleKey.UpArrow,
            Keys.Down => ConsoleKey.DownArrow,
            Keys.Minus => ConsoleKey.OemMinus,
            Keys.Equal => ConsoleKey.OemPlus,
            Keys.Comma => ConsoleKey.OemComma,
            Keys.Period => ConsoleKey.OemPeriod,
            Keys.Semicolon => ConsoleKey.Oem1,
            Keys.Slash => ConsoleKey.Oem2,
            Keys.Grave => ConsoleKey.Oem3,
            Keys.LeftBracket => ConsoleKey.Oem4,
            Keys.Backslash => ConsoleKey.Oem5,
            Keys.RightBracket => ConsoleKey.Oem6,
            Keys.Quote => ConsoleKey.Oem7,
            _ => Option<ConsoleKey>.None,
        }).Bind(key => InputEvent.Keyed(mount, new Shortcut(key, Modifiers(args.Modifiers))));
}
