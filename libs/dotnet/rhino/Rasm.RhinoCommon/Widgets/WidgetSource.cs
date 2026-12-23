using Eto.Forms;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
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

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record WidgetPresence(bool Visible, bool Enabled, double Scale, WidgetStyleSheet StyleSheet) {
    public static readonly WidgetPresence Shown = new(Visible: true, Enabled: true, Scale: 1d, WidgetStyleSheet.Empty);

    public bool Waits { get; init; }
    public Func<Widget, Widget> Project { get; init; } = identity;
    public double EffectiveScale => double.IsFinite(Scale) ? double.Max(Scale, 0.25d) : Shown.Scale;
}

public closed record WidgetSource<TState> where TState : notnull {
    public sealed record State(StateSource<TState> Source, WidgetHost Host) : WidgetSource<TState> {
        public IO<WidgetPresence> Presence { get; init; } = IO.pure(WidgetPresence.Shown);
        public Func<Guid, IO<bool>> AcceptsShortcuts { get; init; } = static _ => IO.pure(value: true);
        public IO<Option<NodaTime.Duration>> Playback { get; init; } = IO.pure(Option<NodaTime.Duration>.None);
        public ObjectResponses<TState> Responses { get; init; } = new();
        public bool Follows { get; init; }
        public Option<Keys> InspectionKey { get; init; }
        internal Atom<bool> Inspecting { get; } = Atom(value: false);
        internal Atom<Option<(Guid Viewport, Point2d Client)>> Pointer { get; } = Atom(Option<(Guid, Point2d)>.None);
        public Atom<Option<Key>> Hovered { get; init; } = Atom(Option<Key>.None);
        internal Atom<Option<Guid>> HoverView { get; } = Atom(Option<Guid>.None);
        public Atom<Option<(Guid Viewport, Key Target)>> Focus { get; } = Atom(Option<(Guid, Key)>.None);
        internal Atom<Option<(Guid Viewport, Key Target)>> Field { get; } = Atom(Option<(Guid, Key)>.None);
        internal Atom<Option<Key>> Captured { get; } = Atom(Option<Key>.None);
        internal Atom<Option<Key>>? SceneHover { get; init; }
        internal Atom<Option<Key>> ObservedHover => SceneHover ?? Hovered;
        public Atom<Option<SessionView>> Session { get; init; } = Atom(Option<SessionView>.None);
        public Atom<HashMap<(Key Pane, Key Control), SkiaSharp.SKRect>> Controls { get; init; } = Atom(HashMap<(Key Pane, Key Control), SkiaSharp.SKRect>());
        internal Option<Key> Held { get; init; }
        public Option<Func<Option<(Option<HashSet<Key>> Selection, TState Value)>, IO<Unit>>> Drafted { get; init; }
        public Atom<Option<SolvedTheme>> Theme { get; init; } = Atom(Option<SolvedTheme>.None);
        internal Func<IO<Unit>, IO<Unit>> Together { get; init; } = static edits => edits;

        public bool IsHoveredIn(Guid viewport) => viewport != Guid.Empty && HoverView.Value == Some(viewport) && ObservedHover.Value.IsSome;
    }

    public sealed record Following(Func<RhinoObject, Option<RhinoObject>> OwnerOf, Func<RhinoDoc, Guid, State> In) : WidgetSource<TState>;

    public sealed record Each(Func<RhinoDoc, State> In) : WidgetSource<TState>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class WidgetSource {
    public static WidgetSource<TState>.Following Following<TState>(CustomObjectDefinition<TState> objects) where TState : notnull
        => new(member => objects.OwnerOf(member).Filter(owner => Live(owner) && objects.State(owner).IsSucc), (doc, id) => {
            Key root = new Key.Named(id.ToString("N"));
            Atom<Option<uint>> pending = Atom(Option<uint>.None);
            Atom<(uint Epoch, Option<uint> Serial)> installed = Atom((0u, Option<uint>.None));
            bool multipart = objects.Parts.IsSome || Owner().Exists(owner => objects.ObjectIds(owner).Count > 1);
            StateSource<TState> source = StateSource.Keyed(
                IO.lift(() => Current().Map(static row => row.Target).ToSeq()).OnMainThread,
                (HostEvent.Of(objects.States(doc).Changed)
                        + DocumentEvents.ObjectReplaced.WithHeadless().In(doc).Choose(args => Conversions.Present(args.Deleted.Id == id || args.Added.Id == id, unit))
                        + (multipart ? HostEvent.Empty<Unit>() : HostEvent.Of(installed).Signal()))
                    .PerTurn().Distinct(static _ => unit, _ => Current().Map(static row => (row.Owner.RuntimeSerialNumber, row.Target))).Signal().Feed,
                commit => commit.Selection.Exists(static keys => keys.IsEmpty) ? unitIO
                    : IO.lift(() => {
                        Option<(RhinoObject Owner, Target<TState> Target)> target = Current();
                        return Fault.Unless(commit.Selection.ForAll(keys => keys.Count is 1 && target.Exists(row => keys.Contains(row.Target.Identity))),
                            RhinoReason.Mismatched, commit.Selection).Map(_ => target);
                    }).Bind(selected => selected.Map(held => Commits.Commit(doc, commit.Name, EditTransaction.Run(edit =>
                        objects.Edit(doc, held.Owner, value => commit.Change(held.Target.Identity, value), edit)),
                        new Redraw.AllViews(Deferred: true)).Map(unit)).IfNone(unitIO)).OnMainThread,
                atomic: true);
            return multipart ? new WidgetSource<TState>.State(source, new WidgetHost.Overlay { Document = Some(doc), Owner = Some(id) })
                : new WidgetSource<TState>.State(source, new WidgetHost.Grips(doc, id)) {
                    Responses = new() {
                        Replaced = Some<Func<TState, Fidelity, IO<RhinoObject>>>((state, fidelity) =>
                            objects.Construct(doc, state, Some(fidelity)).Bind(made => pending.SwapIO(_ => Some(made.RuntimeSerialNumber)).Map(_ => made))),
                        GripPublication = new GripStatePublication<TState>.Installed(edit => IO.lift(() => ignore(Installed(edit.Installed.RuntimeSerialNumber)))),
                    },
                };

            Option<RhinoObject> Owner() => doc.IsClosing ? None : Optional(doc.Objects.FindId(id)).Filter(Live);

            (uint Epoch, Option<uint> Serial) Installed(uint serial)
                => installed.SwapMaybe(held => Conversions.Present(held.Serial != Some(serial), (unchecked(held.Epoch + 1u), Some(serial))));

            Option<(RhinoObject Owner, Target<TState> Target)> Current()
                => from owner in Owner()
                   from state in objects.State(owner).ToOption()
                   let serial = owner.RuntimeSerialNumber
                   let epoch = (pending.Value == Some(serial) ? Installed(serial) : installed.Value).Epoch
                   select (Owner: owner, Target: new Target<TState>(epoch is 0u ? root : new Key.Ordinal(epoch).Under(root), state));
        });

    private static bool Live(RhinoObject owner) => !owner.IsDeleted && !owner.IsInstanceDefinitionGeometry;
}
