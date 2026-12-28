using System.Numerics;
using AppKit;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;

namespace Rasm.Skia.AppKit.Input;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AppKitInput {
    extension(NSEventModifierMask flags) {
        public KeyModifiers KeyModifiers => MacKeys.Modifiers((ulong)flags);
    }

    extension(NSEvent theEvent) {

        // --- [KEYS]

        public Option<(KeyEquivalent Key, KeyModifiers Modifiers)> Stroke
            => MacKeys.Of((theEvent.ModifierFlags.HasFlag(NSEventModifierMask.CommandKeyMask)
                    ? theEvent.GetCharacters(NSEventModifierFlags.Command | (NSEventModifierFlags)(theEvent.ModifierFlags & NSEventModifierMask.ShiftKeyMask))
                    : theEvent.CharactersIgnoringModifiers) ?? "", theEvent.KeyCode)
                .Map(key => (key, theEvent.ModifierFlags.KeyModifiers));

        internal Option<KeyModifiers> Tabbed
            => theEvent.Type is NSEventType.KeyDown
                ? theEvent.Stroke.Filter(static struck => struck.Key is ConsoleKey.Tab).Map(static struck => struck.Modifiers & KeyModifiers.Shift) : None;

        // --- [POINTER]

        internal PointerButton Button
            => (theEvent.ButtonNumber, theEvent.ModifierFlags.HasFlag(NSEventModifierMask.ControlKeyMask)) switch {
                (0, false) => PointerButton.Primary,
                (0, true) or (1, _) => PointerButton.Secondary,
                _ => PointerButton.Auxiliary,
            };

        internal Touches Needed
            => theEvent.Type switch {
                NSEventType.LeftMouseDown or NSEventType.RightMouseDown or NSEventType.OtherMouseDown => theEvent.Button.Takes,
                NSEventType.ScrollWheel => Touches.Scroll,
                NSEventType.Magnify or NSEventType.SmartMagnify or NSEventType.Rotate or NSEventType.BeginGesture or NSEventType.EndGesture => Touches.Magnify,
                _ => Touches.None,
            };

        internal EditPhase GesturePhase
            => theEvent.Phase switch {
                NSEventPhase.Began or NSEventPhase.MayBegin => EditPhase.Begin,
                NSEventPhase.Ended => EditPhase.Commit,
                NSEventPhase.Cancelled => EditPhase.Cancel,
                _ => EditPhase.Step,
            };

        internal Stylus Pen(bool eraser) => new(Fraction.Clamped(theEvent.Pressure), new Vector2((float)theEvent.Tilt.X, (float)theEvent.Tilt.Y), eraser);
    }
}
