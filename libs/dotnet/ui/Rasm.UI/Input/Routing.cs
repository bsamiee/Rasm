using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using SkiaSharp;

namespace Rasm.UI.Input;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record PointerCapture {
    private PointerCapture(Seq<Key> owner, Seq<Key> hit) => (Owner, Hit) = (owner, hit);

    internal Seq<Key> Owner { get; }
    internal Seq<Key> Hit { get; }

    internal Seq<IO<Unit>> Cancelled
        => this switch {
            Part { Track: var track } => track.Cancelled(),
            Handle or Pane => [],
        };

    internal sealed record Part(Seq<Key> Owner, Seq<Key> Hit, Gesture.Press Press, Track Track) : PointerCapture(Owner, Hit) {
        internal bool Opened { get; init; }
    }

    internal sealed record Handle(Seq<Key> Owner, SKPoint From, float Start) : PointerCapture(Owner, Owner);

    internal sealed record Pane(Seq<Key> Owner, SKPoint From, PaneFrame Start, Option<UnitPoint> Edge) : PointerCapture(Owner, Owner) {
        internal SKRect Frame { get; init; } = Start.Frame;

        internal UnitPoint At => new(Share(Frame.Left - Start.Room.Left, Start.Room.Width - Frame.Width), Share(Frame.Top - Start.Room.Top, Start.Room.Height - Frame.Height));

        internal Option<float> Width => Edge.Map(_ => Frame.Width);

        internal CursorShape Cursor => Edge.Match(Some: static _ => CursorShape.Resizing(PhysicalAxis.Horizontal), None: static () => CursorShape.Move);

        internal Pane Dragged(SKPoint at, float least)
            => this with {
                Frame = Edge.Map(edge => (float)edge.X switch {
                    < 0.5f => new SKRect(float.Min(Start.Frame.Left + at.X - From.X, Start.Frame.Right - least), Start.Frame.Top, Start.Frame.Right, Start.Frame.Bottom),
                    _ => new SKRect(Start.Frame.Left, Start.Frame.Top, float.Max(Start.Frame.Right + at.X - From.X, Start.Frame.Left + least), Start.Frame.Bottom),
                })
                    .IfNone(() => SKRect.Create(Start.Frame.Location + (at - From), Start.Frame.Size)),
            };

        private static Fraction Share(float offset, float room)
            => room switch {
                > 0f => Fraction.Clamped(offset / room),
                _ => Fraction.MinValue,
            };
    }
}

internal closed record Latch {
    private Latch(Seq<Key> owner) => Owner = owner;

    internal Seq<Key> Owner { get; }

    internal bool Active
        => this switch {
            Part { Active.IsSome: var live } => live,
            Scroll { Active.IsSome: var live } => live,
        };

    internal Seq<IO<Unit>> Cancelled
        => this switch {
            Part { Active: var active } => active.Map(static live => live.Track.Cancelled()).IfNone([]),
            Scroll => [],
        };

    internal Latch Rested
        => this switch {
            Part part => part with { Active = None },
            Scroll scroll => scroll with { Active = None },
        };

    internal sealed record Part(Seq<Key> Owner, Option<(Gesture Gesture, Track Track)> Active) : Latch(Owner);

    internal sealed record Scroll(Seq<Key> Owner, Option<Gesture.Scroll> Active) : Latch(Owner);
}

internal sealed record Routing {

    // --- [STATE]

    internal static Routing Idle { get; } = new();

    internal Option<(Key Pane, SKPoint At)> Pointer { get; init; }
    internal KeyModifiers Modifiers { get; init; }
    internal Option<PointerCapture> Capture { get; init; }
    internal Option<Latch> Latch { get; init; }
    internal Option<Focus> Focus { get; init; }
    internal HashMap<KeyName, Seq<Key>> Held { get; init; }
    internal Option<(Shortcut.Pressed Next, Seq<Key> Node, NodaTime.Duration Due)> Pending { get; init; }
    internal Option<(Seq<Key> Field, Shortcut.Pressed Chord, Track Track)> Recording { get; init; }

    // --- [DERIVED]

    internal Option<Seq<Key>> Pressed => Capture.Map(static capture => capture.Hit);

    internal Option<PointerCapture.Part> Part
        => Capture.Bind(static capture => capture switch {
            PointerCapture.Part part => Some(part),
            PointerCapture.Handle or PointerCapture.Pane => Option<PointerCapture.Part>.None,
        });

    internal Option<PointerCapture.Pane> Grip
        => Capture.Bind(static capture => capture switch {
            PointerCapture.Pane grip => Some(grip),
            PointerCapture.Part or PointerCapture.Handle => Option<PointerCapture.Pane>.None,
        });

    internal Option<Track> ActiveTrack => Part.Map(static part => part.Track);

    internal Option<SKPoint> At(Key pane) => Pointer.Filter(held => held.Pane == pane).Map(static held => held.At);
}
