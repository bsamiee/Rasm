using Eto.Forms;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.UI;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum HeldKey : uint {
    None = (uint)rasm_rhino_key_flags.none,
    Shift = (uint)rasm_rhino_key_flags.shift,
    Command = (uint)rasm_rhino_key_flags.command,
    Option = (uint)rasm_rhino_key_flags.option,
    Control = (uint)rasm_rhino_key_flags.control,
    Escape = (uint)rasm_rhino_key_flags.escape,
    LeftButton = (uint)rasm_rhino_key_flags.left_button,
    RightButton = (uint)rasm_rhino_key_flags.right_button,
    MiddleButton = (uint)rasm_rhino_key_flags.middle_button,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HeldKeys {
    private static readonly Seq<(Keys Key, HeldKey Held)> s_modifiers = [(Keys.Shift, HeldKey.Shift), (Keys.Application, HeldKey.Command), (Keys.Alt, HeldKey.Option), (Keys.Control, HeldKey.Control)];

    private static readonly Seq<(MouseButtons Button, HeldKey Held)> s_buttons = [
        (MouseButtons.Primary, HeldKey.LeftButton), (MouseButtons.Alternate, HeldKey.RightButton), (MouseButtons.Middle, HeldKey.MiddleButton),
    ];

    public static unsafe IO<HeldKey> Read
        => Native.Available
            ? IO.lift(static () => Native.Value<rasm_rhino_key_flags>(nameof(Read), static keys => HostNative.rasm_rhino_held_keys_read(keys)).Map(static keys => (HeldKey)keys)).OnMainThread
            : IO.lift(static () => (Modifiers: Keyboard.Modifiers, Buttons: Mouse.Buttons))
                .Map(static held => (s_modifiers.Filter(row => held.Modifiers.HasFlag(row.Key)).Map(static row => row.Held)
                        + s_buttons.Filter(row => held.Buttons.HasFlag(row.Button)).Map(static row => row.Held))
                    .Fold(HeldKey.None, static (keys, key) => keys | key));

    public static HostEvent<HeldKey> Changed { get; } = new(
        nameof(Changed),
        static deliver => HostEvent.Of<EventArgs>(static handler => Keyboard.ModifiersChanged += handler, static handler => Keyboard.ModifiersChanged -= handler)
            .Within(_ => Read.Bind(keys => IO.lift(() => deliver(keys)))));

    public static HostEvent<KeyboardKey> Pressed { get; } =
        HostEvent.Of<RhinoApp.KeyboardHookEvent, int>(static handler => RhinoApp.KeyboardEvent += handler, static handler => RhinoApp.KeyboardEvent -= handler,
                static deliver => new RhinoApp.KeyboardHookEvent(deliver))
            .Choose(static key => Conversions.Present(Enum.IsDefined((KeyboardKey)key), (KeyboardKey)key));

    public static HostEvent<Unit> Escaped { get; } =
        HostEvent.Of<EventHandler, EventArgs>(static handler => RhinoApp.EscapeKeyPressed += handler, static handler => RhinoApp.EscapeKeyPressed -= handler,
                static deliver => (_, args) => deliver(args))
            .Signal;
}
