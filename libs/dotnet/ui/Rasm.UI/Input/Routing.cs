using Rasm.UI.Editing;
using Rasm.UI.Interfaces;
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
            Handle => [],
        };

    internal sealed record Part(Seq<Key> Owner, Seq<Key> Hit, Gesture.Press Press, Track Track) : PointerCapture(Owner, Hit);

    internal sealed record Handle(Seq<Key> Owner, SKPoint From, float Start) : PointerCapture(Owner, Owner);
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

    // --- [DERIVED]

    internal Option<Seq<Key>> Pressed => Capture.Map(static capture => capture.Hit);

    internal Option<PointerCapture.Part> Part
        => Capture.Bind(static capture => capture switch {
            PointerCapture.Part part => Some(part),
            PointerCapture.Handle => Option<PointerCapture.Part>.None,
        });

    internal Option<Track> ActiveTrack => Part.Map(static part => part.Track);

    internal Option<SKPoint> At(Key pane) => Pointer.Filter(held => held.Pane == pane).Map(static held => held.At);
}
