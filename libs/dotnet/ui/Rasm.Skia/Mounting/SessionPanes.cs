using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Mounting;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class SessionPanes<TState>(
    Messages messages,
    Func<Func<SessionLayout, SessionLayout>, IO<Unit>> relaid,
    Func<Func<SessionState, SessionState>, IO<Unit>> show,
    Func<Key, IO<Unit>> dismissToast,
    Func<Edit<string>, IO<Unit>> editSearch,
    IO<Unit> unsearched) where TState : notnull {
    internal static Seq<Pane<TState>> Visible(Interface<TState> declared, SessionState state, SessionView view, Snapshot<TState> snapshot)
        => declared.Panes.Filter(pane => (!state.Hidden || pane.WhileHidden) && snapshot.Targets.Head.Exists(head => pane.Shown(head, view))
            && declared.Shows(pane, snapshot, state.Layout.Tool)).Strict();

    internal static bool Opened(Snapshot<TState> snapshot, Pane<TState> pane)
        => pane.Open.ForAll(open => snapshot.Targets.Head.Bind(open.Member.Read).IfNone(noneValue: false));

    internal Seq<PaneContent> Build(
        Interface<TState> declared,
        Mount mount,
        SessionState state,
        SessionView view,
        Snapshot<TState> rawSnapshot,
        Option<UnitPoint> dockEdge,
        Seq<(Key Key, Toast Toast, NodaTime.Duration Lifetime)> toasts,
        Option<PaneContent> question,
        Option<(string Query, Seq<Row<TState>> Rows)> search) {
        Snapshot<TState> snapshot = rawSnapshot with {
            Refused = rawSnapshot.Refused.AddOrUpdateRange(declared.Panes.Choose(pane =>
                from open in pane.Open
                from unfit in mount.Unfit.Find(pane.Key)
                select (open.Property.Key, (Error)Fault.Of(unfit, pane.Key)))),
        };
        SessionLayout layout = state.Layout;
        Key key = layout.Query;
        Option<string> text = layout.Queries.Find(key);
        Bound<string> query = new(key, nameof(SessionLayout.Queries), text, edit =>
            edit.Phase == EditPhase.Cancel
                ? relaid(next => next with { Queries = next.Queries.Remove(key) })
                : IO.lift(() => edit.From(text)).Bind(value => relaid(next => next with { Queries = next.Queries.AddOrUpdate(key, value) }))) {
            Settable = true, Format = snapshot.Format,
        };
        Seq<Group<TState>> Composed(Page<TState> page)
            => (page.Groups + page.Composed.Map(compose => compose(snapshot, view, mount.Theme)).IfNone([]))
                .Map(group => group with { Rows = group.Rows + group.Content(snapshot, query) });
        Seq<Pane<TState>> visible = Visible(declared, state, view, snapshot);
        Seq<PaneContent> panes = visible.Filter(pane => Opened(snapshot, pane)).Map(pane => {
            View content = new Form<TState>(snapshot, Composed(pane)) {
                Layout = layout, Relaid = relaid, Arrangement = pane.Arrangement, Style = pane.Style,
            };
            return Kept(pane.Content(state.Hidden ? content.WithState(StyleState.Inactive) : content, state.Spot), layout);
        });
        return state.Hidden ? panes : Received(declared, snapshot,
            Tools(declared, snapshot, mount, state, view, dockEdge, visible, query, Composed) + panes
            + (toasts.IsEmpty ? Seq<PaneContent>() : Seq(new PaneContent(Slots.Notices, declared.NoticesAt, Tier.Card,
                new Notices(toasts.Map(toast => (toast.Key, Toast: toast.Toast.In(messages, mount.Theme.Host.Format.Culture), toast.Lifetime)), dismissToast))))
            + question.ToSeq()
            + search.Map(open => new PaneContent(Slots.Search, new Place.Modal(), Tier.Menu, new Menu<TState>(Closing(open.Rows), Closing(snapshot, open.Rows)) {
                Messages = messages,
                Query = Some(new Bound<string>(Slots.Search, nameof(Interface<>.Search), Some(open.Query), editSearch) { Settable = true }),
                Preview = item => Recording(layout, open.Rows, item),
            })).ToSeq());
    }

    internal (object Asked, PaneContent Pane, IO<Unit> Dismissed, Option<(Key Pane, Key Node)> Returns) Questioned<TAnswer>(
        Question<TAnswer> question,
        Snapshot<TAnswer> snapshot,
        TaskCompletionSource<Option<TAnswer>> answered,
        SessionLayout layout,
        Mount mount) where TAnswer : notnull {
        CultureInfo culture = mount.Theme.Host.Format.Culture;
        Question<TAnswer> localized = question.In(messages, culture);
        IO<Unit> dismissed = IO.lift(() => ignore(answered.TrySetResult(None)));
        Row<TAnswer> cancel = Row.Run<TAnswer>(localized.Cancel.IfNone(() => messages.Write(culture, "Cancel")), _ => dismissed);
        Row<TAnswer> accept = Row.Run<TAnswer>(localized.Accept.IfNone(() => messages.Write(culture, "OK")),
            state => snapshot.Refused.Keys.ToSeq().Head.Match(
                Some: refused => show(shown => shown with { Focused = Some(refused) }),
                None: () => IO.lift(() => ignore(answered.TrySetResult(Some(state)))))) with { Emphasis = localized.Emphasis };
        return (answered, new PaneContent(Slots.Question, new Place.Modal(), Tier.Modal, new View.Flex(PhysicalAxis.Vertical,
            [
                new View.Text(localized.Title) { Role = TypeRole.Title },
                .. localized.Groups.IsEmpty ? [] : Seq(new View.Scroll(PhysicalAxis.Vertical,
                    new Form<TAnswer>(snapshot, localized.Groups) { Layout = layout, Relaid = relaid }).Grown()),
                new View.Flex(PhysicalAxis.Horizontal, Form.Button(cancel, snapshot), Form.Button(accept, snapshot)) {
                    Align = UnitPoint.TopTrailing, Wraps = true,
                }.Stretched(PhysicalAxis.Horizontal),
            ]) {
            Style = new(Tier.Modal.Role),
            Spoken = Accessible.Derived with { Label = localized.Title },
        }) {
            Entrance = Some<Entrance>(new Entrance.Fade()),
        }, dismissed, mount.Keys.Focused.Bind(static path => path.Head.Map(pane => (Pane: pane, Node: (Key)new Key.Path(path)))));
    }

    private Seq<PaneContent> Tools(Interface<TState> declared, Snapshot<TState> snapshot, Mount mount, SessionState state, SessionView view, Option<UnitPoint> dockEdge,
        Seq<Pane<TState>> visible, Bound<string> query, Func<Page<TState>, Seq<Group<TState>>> compose) {
        SessionLayout layout = state.Layout;
        ToolPanel<TState> panel = new(declared with {
            Tools = declared.Tools.Map(tool => tool.Key == layout.Tool ? tool with { Groups = compose(tool).Strict() } : tool),
        }, snapshot, Bounded(new Key.Named(nameof(SessionLayout.Tool)), Some(layout.Tool), static (next, tool) => next with { Tool = tool })) {
            Session = view,
            Query = Some(query),
            Layout = Some(Bounded(new Key.Named(nameof(SessionState.Layout)), Some(layout), static (_, next) => next)),
        };
        Seq<Row<TState>> switches = visible.Choose(static pane => pane.Open.Map(Row<TState> (open) => (open with { Name = pane.Name }).Styled(keys: pane.Keys)));
        Seq<PaneContent> actions = switches.IsEmpty ? [] : [new PaneContent(Slots.Switches, new Place.Beside(), Tier.Strip, new Toolbar<TState>(switches, snapshot)) {
            WhileHeld = declared.WhileHeld,
        }];
        UnitPoint edge = (mount.Stage.Panel.Map(static panel => panel.Edge) || dockEdge)
            .IfNone(() => snapshot.Format.Culture.TextInfo.IsRightToLeft ? UnitPoint.Leading : UnitPoint.Trailing);
        Side side = edge == UnitPoint.Top ? Side.Top : edge == UnitPoint.Bottom ? Side.Bottom
            : edge == UnitPoint.Leading ? Side.Near : Side.Far;
        Seq<PaneContent> Edge(PanelState panel)
            => declared.Collapses
                ? [new PaneContent(Slots.Edge, new Place.Floating(edge) { Region = Region.Active }, Tier.Strip,
                    new EdgeHandle(Bounded(new Key.Named(nameof(SessionLayout.Panel)), Some(panel), static (next, value) => next with { Panel = value }), side)) { WhileHeld = declared.WhileHeld }]
                : [];
        Seq<PaneContent> Panel(Place place, Seq<PaneContent> edge) => declared.Tools.IsEmpty ? actions : Kept(new PaneContent(Slots.Tools, place, Tier.Panel, panel) {
            WhileHeld = declared.WhileHeld,
        }, layout).Cons(edge + actions);
        return layout.Panel.Switch(
            (Declared: declared, Actions: actions, Edge: (Func<PanelState, Seq<PaneContent>>)Edge, Panel: (Func<Place, Seq<PaneContent>, Seq<PaneContent>>)Panel),
            docked: static held => held.Panel(held.Declared.ToolsAt, held.Edge(PanelState.Docked)),
            undocked: static held => held.Panel(held.Declared.UndockedAt, []),
            collapsed: static held => (held.Declared.Tools.IsEmpty, held.Declared.Collapses) switch {
                (true, _) => held.Actions,
                (false, true) => held.Edge(PanelState.Collapsed) + held.Actions,
                (false, false) => held.Panel(held.Declared.ToolsAt, []),
            },
            closed: static _ => []);
    }

    private static Seq<PaneContent> Received(Interface<TState> declared, Snapshot<TState> snapshot, Seq<PaneContent> contents)
        => declared.Dropped
            .Map(dropped => Drop.Of<Transfer.Files>((files, _, _) =>
                CommandState.Resolve(new Command<TState>.Run(state => dropped(state, files.Entries)), snapshot) switch {
                    CommandState<TState>.Executable { Run: var run } => run,
                    CommandState<TState>.Refused { Reason: var reason } => reason,
                    CommandState<TState>.Offered => Fault.Of(SkiaReason.Missing, typeof(TState)),
                }))
            .Fold(contents, static (held, drop) => held.Map(content => content
                with { Content = content.Content with { Behavior = content.Content.Behavior with { Drop = drop } } }));

    private PaneContent Kept(PaneContent content, SessionLayout layout)
        => content.Place switch {
            Place.Floating { Movable: true } floating => content with {
                Place = layout.Moved.Find(content.Pane).Map(at => (Place)(floating with { At = [at] })).IfNone(floating),
                Width = layout.Sized.Find(content.Pane).Bind(static width => StyleLength.Validated(width).ToOption())
                    .Map(static width => (Sizing)new Sizing.Fixed(width)).IfNone(content.Width),
                Relaid = relaid,
            },
            Place.Floating or Place.Panel or Place.Beside or Place.Pointer or Place.Modal => content,
        };

    private Bound<T> Bounded<T>(Key key, Option<T> value, Func<SessionLayout, T, SessionLayout> written) where T : notnull
        => new(key, key.Identifier, value, edit => (edit.Phase == EditPhase.Commit) switch {
            true => IO.lift(() => edit.From(value)).Bind(next => relaid(layout => written(layout, next))),
            false => unitIO,
        }) {
            Settable = true,
        };

    private Option<View> Recording(SessionLayout layout, Seq<Row<TState>> rows, Key key)
        => from row in Interface<TState>.Within(rows).Find(row => row is Command<TState> && row.Key == key)
           let chord = layout.Keys.Find(key) | row.Keys
           select (View)new ShortcutField(Bounded(key, chord, (next, recorded) => next with { Keys = next.Keys.AddOrUpdate(key, recorded) }) with {
               Name = row.Name.IfNone(key.Identifier),
               Help = row.Help,
           });

    private Snapshot<TState> Closing(Snapshot<TState> snapshot, Seq<Row<TState>> rows) {
        HashSet<Key> kept = toHashSet(Interface<TState>.Within(rows).Choose(static row => row switch {
            Field<TState, bool> or Command<TState> or Display<TState> or Group<TState> => Option<Key>.None,
            Field<TState> field => Some(field.Property.Key),
        }));
        return snapshot with {
            Edited = (property, edit) => snapshot.Edited(property, edit).Bind(_ => when(edit.Phase == EditPhase.Commit && !kept.Contains(property.Key), unsearched).As()),
        };
    }

    private Seq<TRow> Closing<TRow>(Seq<TRow> rows) where TRow : Row<TState>
        => rows.Map(row => (TRow)((Row<TState>)row switch {
            Command<TState>.Run operation => operation with { Effect = state => operation.Effect(state).Map(run => run.Bind(_ => unsearched)) },
            Group<TState> group => group with { Rows = Closing(group.Rows), Actions = Closing(group.Actions) },
            Field<TState> or Command<TState> or Display<TState> => (Row<TState>)row,
        }));
}
