using Rasm.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Sessions;
using SkiaSharp;

namespace Rasm.Skia.Input;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Aiming {
    extension(Mount mount) {
        internal (Mount Next, Dispatch Dispatch) Received(Presentation shown, InputEvent input, Option<Key> named, NodaTime.Duration now)
            => mount.Aimed(shown, input, named.Bind(shown.Find)).Match(
                Some: aim => mount.Receive(aim.Pane.Key, aim.Event.Translated(new SKPoint(-aim.Pane.Frame.Left, -aim.Pane.Frame.Top)), now),
                None: () => (mount, Dispatch.Empty));

        private Option<(PresentedPane Pane, InputEvent Event)> Aimed(Presentation shown, InputEvent input, Option<PresentedPane> named) {
            Option<PresentedPane> pointed = mount.Pointers.Pointer.Bind(at => shown.Find(at.Pane));
            Option<PresentedPane> keyed = named || Owning(mount.Keys.Focused) || pointed || shown.Panes.Last;
            return input switch {
                InputEvent.Pointer pointer when pointer.Phase == EditPhase.Begin => Under(pointer.At, pointer.Button.Takes),
                InputEvent.Pointer pointer when pointer.Phase == EditPhase.Cancel => To(Owning(mount.Pointers.Pressed) || keyed),
                InputEvent.Pointer pointer => To(Owning(mount.Pointers.Pressed)) || Under(pointer.At, pointer.Button.Takes),
                InputEvent.Hover hover => hover.At.Bind(at => Under(at, Touches.None))
                    || Aim(hover.At.IsSome ? pointed : named || pointed, hover with { At = None }),
                InputEvent.Scroll scroll => Latched(scroll.Phase, scroll.At, Touches.Scroll),
                InputEvent.Magnify magnify => Latched(magnify.Phase, magnify.At, Touches.Magnify),
                InputEvent.Rotate rotate => Latched(rotate.Phase, rotate.At, Touches.Magnify),
                InputEvent.Drop drop => (drop.Phase == EditPhase.Cancel ? None : Under(drop.At, Touches.Press))
                    || Aim(keyed, drop with { Phase = EditPhase.Cancel }),
                InputEvent.Perform { Target: EventTarget.At { Point: var at } } perform => Under(at, perform.Action == InputAction.ShowMenu ? Touches.Menu : Touches.Press),
                InputEvent.Perform { Target: EventTarget.Element { Id: var element } } => Holding(element),
                InputEvent.FocusRequested { Element: var element } => Holding(element),
                InputEvent.SelectText { Element: var element } => Holding(element),
                InputEvent.ScrollPosition { Element: var element } => Holding(element),
                InputEvent.Assign { Element: var element } => Holding(element),
                InputEvent.Invoke { Element: var element } => Holding(element),
                InputEvent.Picked { Field: var field } => Holding(field),
                InputEvent.Pasted pasted => To(Owning(mount.Keys.Pastes.Find(held => held.Request == pasted.Request).Map(static held => held.Path))),
                InputEvent.Keystroke or InputEvent.TextInput or InputEvent.Unfocused or InputEvent.Perform => To(keyed),
            };

            Option<PresentedPane> Owning(Option<Seq<Key>> path) => path.Bind(static held => held.Head).Bind(shown.Find);

            static Option<(PresentedPane, InputEvent)> Aim(Option<PresentedPane> pane, InputEvent sent) => pane.Map(held => (held, sent));

            Option<(PresentedPane, InputEvent)> To(Option<PresentedPane> pane) => Aim(pane, input);

            Option<(PresentedPane, InputEvent)> Under(SKPoint at, Touches needed) => To(named || shown.Hit(at, needed));

            Option<(PresentedPane, InputEvent)> Holding(Key element) => To(named || shown.Panes.Rev().Find(pane => pane.Spoken.Find(element).IsSome) || keyed);

            Option<(PresentedPane, InputEvent)> Latched(EditPhase phase, SKPoint at, Touches needed)
                => To(Owning(mount.Pointers.Latch.Filter(held => held.Live && phase != EditPhase.Begin).Map(static held => held.Owner))) || Under(at, needed);
        }
    }
}
