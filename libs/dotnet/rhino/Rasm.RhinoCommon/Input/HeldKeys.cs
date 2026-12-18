using Eto.Forms;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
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
    private static readonly Seq<(Keys Key, HeldKey Held)> s_modifiers = [
        (Keys.Shift, HeldKey.Shift), (Keys.Application, HeldKey.Command), (Keys.Alt, HeldKey.Option), (Keys.Control, HeldKey.Control),
    ];

    private static readonly Seq<(MouseButtons Button, HeldKey Held)> s_buttons = [
        (MouseButtons.Primary, HeldKey.LeftButton), (MouseButtons.Alternate, HeldKey.RightButton), (MouseButtons.Middle, HeldKey.MiddleButton),
    ];

    public static IO<HeldKey> Read => Current.OnMainThread;

    internal static unsafe IO<HeldKey> Current
        => IO.lift(static () => Native.Available).Bind(native => native
            ? IO.lift(static () => Native.Value<rhino_key_flags>(nameof(Read), static keys => HostNative.rhino_held_keys_read(keys)).Map(static keys => (HeldKey)keys))
            : IO.lift(static () => (Keyboard.Modifiers, Mouse.Buttons))
                .Map(static held => (s_modifiers.Filter(row => held.Modifiers.HasFlag(row.Key)).Map(static row => row.Held)
                        + s_buttons.Filter(row => held.Buttons.HasFlag(row.Button)).Map(static row => row.Held))
                    .Fold(HeldKey.None, static (keys, key) => keys | key)));

    public static HostEvent<HeldKey> Changed { get; } = new(
        nameof(Changed),
        static deliver => HostEvent.Of<EventArgs>(static handler => Keyboard.ModifiersChanged += handler, static handler => Keyboard.ModifiersChanged -= handler)
            .Within(_ => Read.Bind(keys => IO.lift(() => deliver(keys)))));

    public static HostEvent<ConsoleKey> Pressed { get; } =
        HostEvent.Of<RhinoApp.KeyboardHookEvent, int>(static handler => RhinoApp.KeyboardEvent += handler, static handler => RhinoApp.KeyboardEvent -= handler,
                static deliver => new RhinoApp.KeyboardHookEvent(deliver))
            .Choose(static key => Conversions.Present(Enum.IsDefined((ConsoleKey)key), (ConsoleKey)key));

    public static HostEvent<Unit> Escaped { get; } =
        HostEvent.Of<EventHandler, EventArgs>(static handler => RhinoApp.EscapeKeyPressed += handler, static handler => RhinoApp.EscapeKeyPressed -= handler,
                static deliver => (_, args) => deliver(args))
            .Signal();
}
