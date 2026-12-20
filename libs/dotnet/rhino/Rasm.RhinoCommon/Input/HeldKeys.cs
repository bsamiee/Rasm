using AppKit;
using Eto.Forms;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Interfaces;
using Rhino;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum HeldKey {
    None = (int)rhino_key_flags.none,
    Shift = (int)rhino_key_flags.shift,
    Command = (int)rhino_key_flags.command,
    Option = (int)rhino_key_flags.option,
    Control = (int)rhino_key_flags.control,
    Escape = (int)rhino_key_flags.escape,
    LeftButton = (int)rhino_key_flags.left_button,
    RightButton = (int)rhino_key_flags.right_button,
    MiddleButton = (int)rhino_key_flags.middle_button,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HeldKeys {
    private static readonly Seq<(Keys Key, HeldKey Held, KeyModifiers Shortcut, uint Native)> s_modifiers = [
        (Keys.Shift, HeldKey.Shift, KeyModifiers.Shift, (uint)NSEventModifierMask.ShiftKeyMask),
        (Keys.Application, HeldKey.Command, KeyModifiers.Primary, (uint)NSEventModifierMask.CommandKeyMask),
        (Keys.Alt, HeldKey.Option, KeyModifiers.Option, (uint)NSEventModifierMask.AlternateKeyMask),
        (Keys.Control, HeldKey.Control, KeyModifiers.Control, (uint)NSEventModifierMask.ControlKeyMask),
    ];

    private static readonly Seq<(MouseButtons Button, HeldKey Held)> s_buttons = [
        (MouseButtons.Primary, HeldKey.LeftButton), (MouseButtons.Alternate, HeldKey.RightButton), (MouseButtons.Middle, HeldKey.MiddleButton),
    ];

    public static IO<HeldKey> Read => Current.OnMainThread;

    internal static KeyModifiers Modifiers(HeldKey held)
        => s_modifiers.Filter(row => held.HasFlag(row.Held)).Fold(KeyModifiers.None, static (keys, row) => keys | row.Shortcut);

    internal static uint NativeModifiers(KeyModifiers modifiers)
        => s_modifiers.Filter(row => modifiers.HasFlag(row.Shortcut)).Fold(0u, static (keys, row) => keys | row.Native);

    internal static unsafe IO<HeldKey> Current
        => IO.lift(static () => Native.Available
            ? Native.Value<rhino_key_flags>(nameof(Read), static keys => HostNative.rhino_held_keys_read(keys)).Map(static keys => (HeldKey)keys)
            : Fin.Succ(PressedAt(Keyboard.Modifiers, Mouse.Buttons)));

    private static HeldKey PressedAt(Keys keys, MouseButtons buttons)
        => s_modifiers.Fold(HeldKey.None, (held, row) => keys.HasFlag(row.Key) ? held | row.Held : held)
            | s_buttons.Fold(HeldKey.None, (held, row) => buttons.HasFlag(row.Button) ? held | row.Held : held);

    public static HostEvent<HeldKey> Changed { get; } = new(
        nameof(Changed),
        static deliver => HostEvent.Of<EventArgs>(static handler => Keyboard.ModifiersChanged += handler, static handler => Keyboard.ModifiersChanged -= handler)
            .Within(_ => Read.Bind(keys => IO.lift(() => deliver(keys)))));

    public static HostEvent<ConsoleKey> Pressed { get; } =
        HostEvent.Of<RhinoApp.KeyboardHookEvent, int>(static handler => RhinoApp.KeyboardEvent += handler, static handler => RhinoApp.KeyboardEvent -= handler,
                static deliver => new RhinoApp.KeyboardHookEvent(deliver))
            .Choose(static key => Conversions.Present(Enum.IsDefined((ConsoleKey)key), (ConsoleKey)key));

    public static HostEvent<Unit> Escaped => ApplicationEvents.EscapeKeyPressed;
}
