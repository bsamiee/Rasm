using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Mounting;

public sealed partial class InterfaceSession<TState> {
    // --- [PANES]

    private Fin<(Held Next, Dispatch Dispatch)> Reshown(Held held, SessionState state) {
        Held next = held with { State = state, Snapshot = held.Snapshot with { Hovered = state.Hovered } };
        Mount mount = state.Layout.Tool == held.State.Layout.Tool ? held.Mount
            : held.Mount with { Laid = held.Mount.Laid with { Pictures = [] } };
        return from shown in mount.Show(Panes(next), Now)
               let focused = state.Focused == held.State.Focused ? (shown.Next, Dispatch: Dispatch.Empty) : shown.Next.Focus(state.Focused, Now)
               select (next with { Mount = focused.Next }, shown.Dispatch.Combine(focused.Dispatch));
    }

    private Fin<(Held Next, Dispatch Dispatch)> Searched(Held held, Seq<Row<TState>> rows) => Reshown(held with { Search = Some(("", rows)) }, held.State);

    private bool Visible(Held held, Pane<TState> pane)
        => (!held.State.Hidden || pane.WhileHidden) && held.Snapshot.Targets.Head.Exists(head => pane.Shown(head, held.View))
            && _declared.Shows(pane, held.Snapshot, held.State.Layout.Tool);

    private Seq<PaneContent> Panes(Held held) {
        Snapshot<TState> snapshot = Refusing(held);
        SessionLayout layout = held.State.Layout;
        Key key = layout.Query;
        Option<string> text = layout.Queries.Find(key);
        Bound<string> query = new(key, nameof(SessionLayout.Queries), text, edit =>
            edit.Phase == EditPhase.Cancel
                ? Relaid(next => next with { Queries = next.Queries.Remove(key) })
                : IO.lift(() => edit.From(text)).Bind(value => Relaid(next => next with { Queries = next.Queries.AddOrUpdate(key, value) }))) {
            Settable = true, Format = snapshot.Format,
        };
        Group<TState> Composed(Group<TState> group) => group with { Rows = group.Rows + group.Content(snapshot, held.View, held.Mount.Theme, query) };
        Seq<Pane<TState>> visible = _declared.Panes.Filter(pane => Visible(held, pane)).Strict();
        Seq<PaneContent> panes = visible.Filter(pane => Opened(snapshot, pane)).Map(pane => {
            View content = new Form<TState>(snapshot, Interface<TState>.Grouped(pane.Groups).Map(Composed)) {
                Layout = layout, Relaid = Relaid, Arrangement = pane.Arrangement, Style = pane.Style,
            };
            Place place = pane.Place is Place.Pointer pointer ? pointer with { Anchor = held.State.Spot } : pane.Place;
            return Kept(new PaneContent(pane.Key, place, pane.Tier.IfNone(Tier.Card),
                held.State.Hidden ? content.WithState(StyleState.Inactive) : content) {
                Width = pane.Width, Height = pane.Height, Entrance = pane.Entrance, Captured = pane.Captured,
            }, layout);
        });
        return held.State.Hidden ? panes : Received(snapshot,
            Tools(snapshot, held, visible, query, Composed) + panes
            + (held.Toasts.IsEmpty ? Seq<PaneContent>() : Seq(new PaneContent(Key.Slot.Notices, _declared.NoticesAt, Tier.Card,
                new Notices(held.Toasts, key => Stepped(next => Reshown(next with { Toasts = next.Toasts.Filter(toast => toast.Key != key) }, next.State)).Map(static _ => unit)))))
            + held.Questions.Last.Map(static question => question.Pane).ToSeq()
            + held.Search.Map(search => new PaneContent(Key.Slot.Search, new Place.Modal(), Tier.Menu, new Menu<TState>(Closing(search.Rows), Closing(snapshot, search.Rows)) {
                Query = Some(new Bound<string>(Key.Slot.Search, nameof(Interface<>.Search), Some(search.Query), edit => Stepped(next =>
                    next.Search.Match(
                        Some: open => edit.Phase == EditPhase.Cancel ? Reshown(next with { Search = None }, next.State)
                            : edit.Change(open.Query).Bind(query => Reshown(next with { Search = Some(open with { Query = query }) }, next.State)),
                        None: () => Unchanged(next))).Map(static _ => unit)) { Settable = true }),
                Preview = key => Recording(layout, search.Rows, key),
            })).ToSeq());
    }

    private Snapshot<TState> Refusing(Held held)
        => held.Snapshot with {
            Refused = held.Snapshot.Refused.AddOrUpdateRange(_declared.Panes.Choose(pane =>
                from open in pane.Open
                from unfit in held.Mount.Unfit.Find(pane.Key)
                select (open.Property.Key, (Error)Fault.Of(unfit, pane.Key)))),
        };

    private Seq<PaneContent> Tools(Snapshot<TState> snapshot, Held held, Seq<Pane<TState>> visible, Bound<string> query, Func<Group<TState>, Group<TState>> compose) {
        SessionLayout layout = held.State.Layout;
        ToolPanel<TState> panel = new(_declared with {
            Tools = _declared.Tools.Map(tool => tool.Key == layout.Tool ? tool with { Groups = tool.Groups.Map(compose).Strict() } : tool),
        }, snapshot, Bounded(new Key.Named(nameof(SessionLayout.Tool)), Some(layout.Tool), static (next, tool) => next with { Tool = tool })) {
            Session = held.View,
            Query = Some(query),
            Layout = Some(Bounded(new Key.Named(nameof(SessionState.Layout)), Some(layout), static (_, next) => next)),
        };
        Seq<Row<TState>> switches = visible.Choose(static pane => pane.Open.Map(Row<TState> (open) => open with { Name = pane.Name }));
        Seq<PaneContent> actions = switches.IsEmpty ? [] : [new PaneContent(Key.Slot.Switches, new Place.Beside(), Tier.Strip, new Strip<TState>(switches, snapshot))];
        UnitPoint edge = (held.Mount.Stage.Panel.Map(static panel => panel.Edge) || held.DockEdge)
            .IfNone(() => snapshot.Format.Culture.TextInfo.IsRightToLeft ? UnitPoint.Leading : UnitPoint.Trailing);
        Side side = edge == UnitPoint.Top ? Side.Top : edge == UnitPoint.Bottom ? Side.Bottom
            : edge == UnitPoint.Leading ? Side.Near : Side.Far;
        Seq<PaneContent> Edge(PanelState panel)
            => _declared.Collapses
                ? [new PaneContent(Key.Slot.Edge, new Place.Floating(edge) { Region = Region.Active }, Tier.Strip,
                    new EdgeHandle(Bounded(new Key.Named(nameof(SessionLayout.Panel)), Some(panel), static (next, value) => next with { Panel = value }), side))]
                : [];
        Seq<PaneContent> Panel(Place place, Seq<PaneContent> edge) => _declared.Tools.IsEmpty ? actions : Kept(new PaneContent(Key.Slot.Tools, place, Tier.Panel, panel), layout).Cons(edge + actions);
        return layout.Panel.Switch(
            (Declared: _declared, Actions: actions, Edge: (Func<PanelState, Seq<PaneContent>>)Edge, Panel: (Func<Place, Seq<PaneContent>, Seq<PaneContent>>)Panel),
            docked: static held => held.Panel(held.Declared.ToolsAt, held.Edge(PanelState.Docked)),
            undocked: static held => held.Panel(new Place.Floating(UnitPoint.Center) { Movable = true }, []),
            collapsed: static held => (held.Declared.Tools.IsEmpty, held.Declared.Collapses) switch {
                (true, _) => held.Actions,
                (false, true) => held.Edge(PanelState.Collapsed) + held.Actions,
                (false, false) => held.Panel(held.Declared.ToolsAt, []),
            },
            closed: static _ => []);
    }

    private Seq<PaneContent> Received(Snapshot<TState> snapshot, Seq<PaneContent> contents)
        => _declared.Dropped
            .Map(dropped => Drop.Of<Transfer.Files>((files, _, _) => Strip<TState>.Ran(new Operation<TState>(state => dropped(state, files.Entries)), snapshot)
                .Bind(static run => run.ToFin(Fault.Of(SkiaReason.Missing, typeof(TState))))))
            .Fold(contents, static (held, drop) => held.Map(content => content
                with { Content = content.Content with { Behavior = content.Content.Behavior with { Drop = drop } } }));

    private PaneContent Kept(PaneContent content, SessionLayout layout)
        => content.Place switch {
            Place.Floating { Movable: true } floating => content with {
                Place = layout.Moved.Find(content.Pane).Map(at => (Place)(floating with { At = at })).IfNone(floating),
                Width = layout.Sized.Find(content.Pane).Bind(static width => Metric.Points.Validated(width).ToOption())
                    .Map(static width => (Sizing)new Sizing.Fixed(width)).IfNone(content.Width),
                Relaid = Relaid,
            },
            Place.Floating or Place.Panel or Place.Beside or Place.Pointer or Place.Modal => content,
        };

    private Bound<T> Bounded<T>(Key key, Option<T> value, Func<SessionLayout, T, SessionLayout> written) where T : notnull
        => new(key, key.Identifier, value, edit => (edit.Phase == EditPhase.Commit) switch {
            true => IO.lift(() => edit.From(value)).Bind(next => Relaid(layout => written(layout, next))),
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

    private IO<Unit> Unsearched => Stepped(next => Reshown(next with { Search = None }, next.State)).Map(static _ => unit);

    private Snapshot<TState> Closing(Snapshot<TState> snapshot, Seq<Row<TState>> rows) {
        HashSet<Key> kept = toHashSet(Interface<TState>.Within(rows).Choose(static row => row switch {
            Field<TState, bool> or Command<TState> or Display<TState> or Group<TState> => Option<Key>.None,
            Field<TState> field => Some(field.Property.Key),
        }));
        return snapshot with {
            Edited = (property, edit) => snapshot.Edited(property, edit).Bind(_ => when(edit.Phase == EditPhase.Commit && !kept.Contains(property.Key), Unsearched).As()),
        };
    }

    private Seq<TRow> Closing<TRow>(Seq<TRow> rows) where TRow : Row<TState>
        => rows.Map(row => (TRow)((Row<TState>)row switch {
            Operation<TState> operation => operation with { Effect = state => operation.Effect(state).Map(run => run.Bind(_ => Unsearched)) },
            Group<TState> group => group with { Rows = Closing(group.Rows), Actions = Closing(group.Actions) },
            Field<TState> or Command<TState> or Display<TState> => (Row<TState>)row,
        }));

    private static bool Opened(Snapshot<TState> snapshot, Pane<TState> pane) => pane.Open.ForAll(open => snapshot.Targets.Head.Bind(open.Member.Read).IfNone(noneValue: false));
}
