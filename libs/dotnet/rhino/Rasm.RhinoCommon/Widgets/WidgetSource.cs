using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Skia.Editing;
using Rasm.Skia.Mounting;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets;

public sealed record WidgetPresence(bool Visible, bool Enabled, double Scale, WidgetStyleSheet StyleSheet) {
    public static readonly WidgetPresence Shown = new(Visible: true, Enabled: true, Scale: 1d, WidgetStyleSheet.Empty);

    public bool Waits { get; init; }
}

public closed record WidgetSource<TState> where TState : notnull {
    public sealed record State(StateSource<TState> Source, WidgetHost Host) : WidgetSource<TState> {
        public IO<WidgetPresence> Presence { get; init; } = IO.pure(WidgetPresence.Shown);
        public IO<Option<NodaTime.Duration>> Playback { get; init; } = IO.pure(Option<NodaTime.Duration>.None);
        public Func<Widget, Widget> Project { get; init; } = static widget => widget;
        public ObjectResponses<TState> Responses { get; init; } = new();
        public bool Follows { get; init; }
        public Option<Eto.Forms.Keys> InspectionKey { get; init; }
        internal Atom<bool> Inspecting { get; } = Atom(value: false);
        internal Atom<Option<(Guid Viewport, Point2d Client)>> Pointer { get; } = Atom(Option<(Guid, Point2d)>.None);
        public Atom<Option<Key>> Hovered { get; init; } = Atom(Option<Key>.None);
        internal Atom<Option<Key>> Captured { get; } = Atom(Option<Key>.None);
        internal Atom<Option<Key>>? SceneHover { get; init; }
        internal Atom<Option<Key>> ObservedHover => SceneHover ?? Hovered;
        public Atom<Option<SessionView>> Session { get; init; } = Atom(Option<SessionView>.None);
        public Atom<HashMap<(Key Pane, Key Control), SkiaSharp.SKRect>> Controls { get; init; } = Atom(HashMap<(Key Pane, Key Control), SkiaSharp.SKRect>());
        internal Option<Key> Held { get; init; }
        public Option<Func<Option<TState>, IO<Unit>>> Drafted { get; init; }
        public Atom<Option<SolvedTheme>> Theme { get; init; } = Atom(Option<SolvedTheme>.None);
        internal Func<IO<Unit>, IO<Unit>> Together { get; init; } = static edits => edits;
    }

    public sealed record Following(Func<RhinoObject, bool> Owns, Func<RhinoDoc, Guid, State> In) : WidgetSource<TState>;

    public sealed record Each(Func<RhinoDoc, State> In) : WidgetSource<TState>;
}

public static class WidgetSource {
    public static WidgetSource<TState>.Following Following<TState>(CustomObjectDefinition<TState> objects) where TState : notnull
        => new(owner => objects.State(owner).IsSucc, (doc, id) => new WidgetSource<TState>.State(objects.Selected(doc, Some(id)), new WidgetHost.Grips(doc, id)) {
            Responses = new() { Replaced = Some<Func<TState, Fidelity, IO<RhinoObject>>>((state, fidelity) => objects.Construct(doc, state, Some(fidelity))) },
        });
}
