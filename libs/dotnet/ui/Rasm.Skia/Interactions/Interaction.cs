using Rasm.Editing;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Interactions;

// --- [TYPES] ---------------------------------------------------------------------------

public closed partial record Interaction {
    public sealed record Press(Func<SKRect, IO<Unit>> Run) : Interaction {
        public Option<NodaTime.Duration> Repeats { get; init; }
        public Option<Func<SKRect, IO<Unit>>> RepeatAction { get; init; }
        public Option<IO<Unit>> Cancelled { get; init; }
        public Option<Func<SKRect, IO<Unit>>> Secondary { get; init; }
        public Option<IO<Unit>> Reset { get; init; }
        public Option<IO<Unit>> Delete { get; init; }

        public Option<Func<SKRect, IO<Unit>>> Activated { get; init; }
        public Option<Func<bool, IO<Unit>>> Held { get; init; }

        internal Reply Holding(SKRect bounds, Func<SKPoint, bool>? hit = null)
            => new([], Some(new Track(_ => Holding(bounds, hit),
                gesture => gesture is Gesture.Press press && (hit ?? bounds.Contains)(press.Pointer) ? [Run(bounds)] : Cancelled.ToSeq(),
                Cancelled.ToSeq)));

        internal bool CanPerform(InputAction act)
            => act.SwitchPartially(
                this,
                @default: static (_, action) => action.Activates,
                showMenu: static held => held.Secondary.IsSome,
                reset: static held => held.Reset.IsSome,
                delete: static held => held.Delete.IsSome);

        internal Option<IO<Unit>> Acted(InputAction act, SKRect bounds)
            => act.SwitchPartially(
                (Press: this, Bounds: bounds),
                @default: static (held, action) => action.Activates
                    ? Some(held.Press.Held.Map(hold => hold(true).Bind(_ => hold(false)).Bind(_ => held.Press.Run(held.Bounds))).IfNone(() => held.Press.Run(held.Bounds)))
                    : None,
                showMenu: static held => held.Press.Secondary.Map(secondary => secondary(held.Bounds)),
                reset: static held => held.Press.Reset,
                delete: static held => held.Press.Delete);
    }

    internal HashSet<Seq<Key>> Offers(LayoutNode owner)
        => this switch {
            Choose choose => toHashSet(owner.Path.Cons(choose.Tiles(owner).Map(static tile => tile.Layout.Path))),
            Drag drag => drag.Offered(owner),
            Press or Navigate or Trace or Select or Enter or Chord or Browse => [owner.Path],
        };

    internal Option<Seq<Key>> Revealed(LayoutNode layout)
        => this switch {
            Choose choose => choose.Led(layout),
            Drag drag => drag.Led(layout),
            Press or Navigate or Trace or Select or Enter or Chord or Browse => None,
        };

    internal Seq<IO<Unit>> Watched(Option<HoverState> before, HoverState after)
        => this switch {
            Choose choose => choose.Reported(before, after),
            Press or Drag or Navigate or Trace or Select or Enter or Chord or Browse => [],
        };

    internal Option<CursorShape> Cursor(HitTarget aim, SKPoint at)
        => this switch {
            Press => Some(aim.Owner.Layout.Style.Role == StyleRole.Link ? CursorShape.Pointer : CursorShape.Default),
            Choose choose => choose.HoverCursor(aim),
            Drag drag => drag.HoverCursor(aim, at),
            Navigate navigate => navigate.HoverCursor(aim),
            Trace => aim.Frame.Map(static _ => CursorShape.Crosshair),
            Select => Some(CursorShape.Text),
            Enter enter => enter.Text.Settable || !enter.Rules.Secret ? Some(CursorShape.Text) : None,
            Chord or Browse => Some(CursorShape.Default),
        };

    internal bool CanPerform(InputAction act, HitTarget aim)
        => this switch {
            Drag drag => drag.Performs(act, aim),
            Enter enter => enter.CanPerform(act),
            Select select => select.CanPerform(act),
            Press press => press.CanPerform(act),
            Browse => act.Activates,
            Chord => act == InputAction.Cancel,
            Choose or Navigate or Trace => aim.Performed(this, new Gesture.Perform(act)).IsSome,
        };

    private static Reply Carried(IO<DataTransfer> lifted, CursorShape cursor)
        => new([], Some(new Track(static _ => new Reply([], None), static _ => [], static () => []) { Cursor = cursor, Lifted = Some(lifted) }));
}
