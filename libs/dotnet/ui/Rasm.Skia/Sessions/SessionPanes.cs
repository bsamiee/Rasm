using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Sessions;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class SessionPanes<TState>(
    Messages messages,
    Func<Func<SessionLayout, SessionLayout>, IO<Unit>> relaid,
    Func<Func<SessionState, SessionState>, IO<Unit>> show,
    Func<Key, IO<Unit>> dismissToast,
    Func<Key, string, IO<Unit>> announce,
    Func<Edit<string>, IO<Unit>> editSearch,
    IO<Unit> unsearched) where TState : notnull {
    private sealed record Inputs(Interface<TState> Declared, SessionState State, SessionView View, Snapshot<TState> Snapshot, SolvedTheme Theme, Option<UnitPoint> DockEdge,
        Seq<Pane<TState>> Visible, Seq<(Key Key, Toast Toast, NodaTime.Duration Lifetime)> Toasts, Option<PaneContent> Question, Option<(string Query, Seq<Row<TState>> Rows)> Search);

    private sealed record Built(SpotReading Reading, Option<Spot> Spot, Seq<PaneContent> Contents);

    private Option<Inputs> _inputs;
    private HashMap<Key, Built> _built;

    private Bound<T> Bounded<T>(Key key, Option<T> value, Func<SessionLayout, T, SessionLayout> written) where T : notnull
        => new(key, key.Identifier, value, edit => (edit.Phase == EditPhase.Commit) switch {
            true => IO.lift(() => edit.From(value)).Bind(next => relaid(layout => written(layout, next))),
            false => unitIO,
        }) {
            Settable = true,
        };

    // --- [PANES]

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
        Bound<SessionLayout> remembered = new(new Key.Named(nameof(SessionState.Layout)), nameof(SessionState.Layout), Some(layout),
            edit => IO.lift(edit.From(Some(layout))).Bind(_ => relaid(held => edit.Change(held).IfFail(held)))) { Settable = true };
        Bound<string> typed = remembered.Query(layout.Query) with { Format = snapshot.Format };
        Bound<string> query = typed with {
            Edited = edit => edit.Phase == EditPhase.Cancel ? relaid(next => next with { Queries = next.Queries.Remove(layout.Query) }) : typed.Edited(edit),
        };
        Seq<Pane<TState>> visible = Visible(declared, state, view, snapshot);
        Inputs inputs = new(declared, state with { Spot = None }, view with { Spot = None }, snapshot, mount.Theme, dockEdge, visible, toasts, question, search);
        if (_inputs != Some(inputs))
            (_inputs, _built) = (inputs, []);

        Seq<PaneContent> panes = visible.Filter(pane => Opened(snapshot, pane)).Bind(pane => Recalled(pane.Key, shown => {
            View content = new Form<TState>(snapshot) { Groups = Composed(pane, shown), Arrangement = pane.Arrangement, Style = pane.Style };
            return [Kept(pane.Content(state.Hidden ? content.WithState(StyleState.Inactive) : content), layout, pane.Name, snapshot.Format)];
        }).Map(content => content.Place is Place.Pointer ? content with { Place = content.Place.Anchored(state.Spot) } : content)).Strict();
        return state.Hidden ? panes
            : Recalled(Slots.Tools, shown => Tools(declared, snapshot, mount, layout, dockEdge, visible, query, page => Composed(page, shown))) + panes
            + Recalled(Slots.Notices, _ => toasts.IsEmpty ? [] : [new PaneContent(Slots.Notices, declared.NoticesAt, Tier.Card,
                new Notices(toasts.Map(toast => (toast.Key, Toast: toast.Toast.In(messages, mount.Theme.Host.Format.Culture), toast.Lifetime)), dismissToast))])
            + Recalled(Slots.Question, _ => question.ToSeq())
            + Recalled(Slots.Search, _ => search.Map(open => new PaneContent(Slots.Search, new Place.Modal(), Tier.Menu, new Menu<TState>(
                open.Rows.Rewritten((Command<TState>.Run run) => run with { Effect = held => run.Effect(held).Map(effect => effect.Bind(_ => unsearched)) }),
                Closing(snapshot, open.Rows)) {
                Messages = messages,
                Query = Some(new Bound<string>(Slots.Search, nameof(Interface<>.Search), Some(open.Query), editSearch) { Settable = true }),
                Preview = item => Recording(layout, open.Rows, item),
            })).ToSeq());

        Seq<Group<TState>> Composed(Page<TState> page, SessionView shown)
            => (page.Groups + page.Composed.Map(compose => compose(snapshot, shown, mount.Theme)).IfNone([]))
                .Map(group => group with { Rows = group.Rows + group.Content(snapshot, query) });

        Seq<PaneContent> Recalled(Key slot, Func<SessionView, Seq<PaneContent>> build) {
            Option<Built> kept = _built.Find(slot).Filter(held => !held.Reading.Taken || held.Spot == state.Spot);
            _ = kept.Iter(held => held.Reading.Follow(state.Spot));
            return kept.Map(static held => held.Contents).IfNone(() => {
                SpotReading reading = new(state.Spot);
                Seq<PaneContent> contents = build(view with { Reading = reading });
                Seq<PaneContent> built = (state.Hidden ? contents : Received(declared, snapshot, contents)).Map(content => content with { Layout = Some(remembered) }).Strict();
                _built = _built.AddOrUpdate(slot, new Built(reading, state.Spot, built));
                return built;
            });
        }
    }

    private Seq<PaneContent> Tools(Interface<TState> declared, Snapshot<TState> snapshot, Mount mount, SessionLayout layout, Option<UnitPoint> dockEdge,
        Seq<Pane<TState>> visible, Bound<string> query, Func<Page<TState>, Seq<Group<TState>>> compose) {
        PanelState state = layout.Panel;
        Seq<Tool<TState>> tools = declared.Shown(snapshot).Strict();
        Option<Tool<TState>> current = Interface<TState>.Current(tools, layout.Tool);
        UnitPoint edge = (mount.Stage.DockEdge || dockEdge)
            .IfNone(() => snapshot.Format.Culture.TextInfo.IsRightToLeft ? UnitPoint.Leading : UnitPoint.Trailing);
        Seq<Row<TState>> switches = visible.Choose(static pane => pane.Open.Map(Row<TState> (open) => (open with { Name = pane.Name }).Styled(keys: pane.Keys)));
        Seq<PaneContent> panel = declared.Tools.IsEmpty ? [] : Shown().ToSeq() + Collapsed().ToSeq();
        return state == PanelState.Closed || switches.IsEmpty ? panel
            : panel.Add(new PaneContent(Slots.Switches, new Place.Beside(), Tier.Strip, new Toolbar<TState>(switches, snapshot)) { WhileHeld = declared.WhileHeld });

        Option<PaneContent> Shown()
            => declared.Arranged(state).Map(arranged => Kept(new PaneContent(Slots.Tools, Placed(arranged.Place), Tier.Panel, new ToolPanel<TState>(declared with {
                Tools = declared.Tools.Map(tool => current.Exists(shown => shown.Key == tool.Key) ? tool with { Groups = compose(tool).Strict() } : tool),
            }, snapshot, Bounded(new Key.Named(nameof(SessionLayout.Tool)), Some(layout.Tool), static (next, tool) => next with { Tool = tool })) {
                Layout = arranged,
                Query = Some(query),
            }) {
                Width = current.Bind(static tool => tool.Width).Filter(_ => arranged.Place is Place.Floating).IfNone(arranged.Width),
                Height = Covering(arranged),
                WhileHeld = declared.WhileHeld,
            }, layout, current.Map(static tool => tool.Name), snapshot.Format));

        Place Placed(Place place)
            => place is Place.Beside { Source.IsNone: true } beside && state == PanelState.Flyout ? beside with { Source = current.Map(IconKey) } : place;

        Sizing Covering(PanelArrangement arranged) {
            float most = (float)arranged.MaxHeight * mount.Stage.Active.Map(static region => region.Frame.Height).IfNone(mount.Stage.Bounds.Height);
            return arranged.MaxHeight == Fraction.MaxValue ? arranged.Height
                : arranged.Height with { Max = StyleLength.Validated(arranged.Height.Max.Map(mount.Theme.Points).Fold(most, float.Min)).ToOption() };
        }

        Option<PaneContent> Collapsed()
            => declared.Collapsed.Bind(collapsed => collapsed switch {
                CollapsedPanel.Icons icons when icons.Stays || state == PanelState.Collapsed || state == PanelState.Flyout => Some(Kept(Iconed(icons), layout, None, snapshot.Format)),
                CollapsedPanel.Icons or CollapsedPanel.Handle => state == PanelState.Docked || state == PanelState.Collapsed ? Some(Handle()) : Option<PaneContent>.None,
            });

        PaneContent Handle()
            => new(Slots.Edge, new Place.Floating(edge) { Region = Region.Active }, Tier.Strip, new EdgeHandle(
                Bounded(new Key.Named(nameof(SessionLayout.Panel)), Some(state), static (next, panel) => next with { Panel = panel }), edge)) {
                WhileHeld = declared.WhileHeld,
            };

        PaneContent Iconed(CollapsedPanel.Icons icons) {
            Place place = icons.At.IfNone(() => new Place.Floating(edge) { Region = Region.Active });
            Group<TState> group = new(tools.Map<Row<TState>>(tool => (Row.Run<TState>(tool.Name, _ => relaid(held => declared.Toggled(held, tool.Key))) with {
                Key = IconKey(tool),
                Help = tool.Help,
            }).Styled(icon: tool.Icon, keys: tool.Keys))) { Key = Slots.Edge };
            return new(Slots.Edge, place, Tier.Strip, new Toolbar<TState>(declared.Bar.Map(rows => rows(group)).IfNone(() => [group, .. declared.Commands]), snapshot) {
                Axis = icons.Axis.IfNone(() => place is Place.Floating { At: [var at, ..] } && at != UnitPoint.Leading && at != UnitPoint.Trailing ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical),
                Chosen = declared.Arranged(state).IsSome ? toHashSet(current.Map(IconKey).ToSeq()) : [],
            }.Styled(icons.Style)) { WhileHeld = declared.WhileHeld };
        }

        static Key IconKey(Tool<TState> tool) => tool.Key.Under(Slots.Edge);
    }

    private static Seq<PaneContent> Received(Interface<TState> declared, Snapshot<TState> snapshot, Seq<PaneContent> contents)
        => declared.Dropped
            .Map(dropped => new Drop((transfer, _, _) =>
                CommandState.Resolve(new Command<TState>.Run(state => dropped(state, transfer)), snapshot) switch {
                    CommandState<TState>.Executable { Run: var run } => run,
                    CommandState<TState>.Refused { Reason: var reason } => reason,
                    CommandState<TState>.Offered => Fault.Of(SkiaReason.Missing, typeof(TState)),
                }))
            .Fold(contents, static (held, drop) => held.Map(content => content
                with { Content = content.Content with { Behavior = content.Content.Behavior with { Drop = drop } } }));

    private PaneContent Kept(PaneContent content, SessionLayout layout, Option<string> name, QuantityFormat format) {
        return content.Place switch {
            Place.Floating { Movable: true } floating => content with {
                Place = floating with {
                    At = layout.Moved.Find(content.Pane).Map(static at => Seq(at)).IfNone(floating.At),
                    Window = layout.Windows.Find(content.Pane),
                },
                Width = layout.Sized.Find(content.Pane).Bind(static width => StyleLength.Validated(width).ToOption())
                    .Map(static width => (Sizing)new Sizing.Fixed(width)).IfNone(content.Width),
                Content = content.Content with {
                    Behavior = content.Content.Behavior with { Menu = content.Content.Behavior.Menu + Moves(layout.Moved.Find(content.Pane) || (floating.At is [var only] ? Some(only) : None)) },
                    Accessibility = content.Content.Accessibility.Combine(new() { Role = AccessibilityRole.Group, Label = name }),
                },
            },
            Place.Floating or Place.Panel or Place.Beside or Place.Pointer or Place.Modal => content,
        };

        Seq<Command<Unit>> Moves(Option<UnitPoint> stands)
            => (from down in Fraction.Partition(3)
                from across in Fraction.Partition(3)
                let to = new UnitPoint(across, down)
                where stands != Some(to)
                let row = Named(down, "top", "bottom")
                let column = Named(across, "left", "right")
                let place = messages.Write(format.Culture, "Pane.Place", ("across", column), ("down", row))
                select (Command<Unit>)(Row.Run<Unit>(messages.Write(format.Culture, "Pane.Move", ("place", place)),
                    _ => relaid(next => next with { Moved = next.Moved.AddOrUpdate(content.Pane, to), Windows = next.Windows.Remove(content.Pane) }) >> announce(content.Pane, format.Listed(name.ToSeq().Add(place)))) with {
                    Key = new Key.Named($"{nameof(SessionLayout.Moved)}:{row}:{column}").Under(content.Pane),
                })).Strict();

        static string Named(Fraction at, string low, string high) => at == Fraction.MinValue ? low : at == Fraction.MaxValue ? high : "center";
    }

    // --- [OVERLAYS]

    internal (object Asked, PaneContent Pane, IO<Unit> Dismissed, Option<(Key Pane, Key Node)> Returns) Questioned<TAnswer>(
        Question<TAnswer> question,
        Snapshot<TAnswer> snapshot,
        TaskCompletionSource<Option<TAnswer>> answered,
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
                    new Form<TAnswer>(snapshot, localized.Groups)).Grown()),
                new View.Flex(PhysicalAxis.Horizontal, cancel.Button(snapshot), accept.Button(snapshot)) {
                    Align = UnitPoint.TopTrailing, Wraps = true,
                }.Stretched(PhysicalAxis.Horizontal),
            ]) {
            Style = new(Tier.Modal.Role),
            Accessibility = new() { Label = localized.Title },
        }) {
            Entrance = Some<Entrance>(new Entrance.Fade()),
        }, dismissed, mount.Returns);
    }

    private Option<View> Recording(SessionLayout layout, Seq<Row<TState>> rows, Key key)
        => from row in rows.Bind(static row => row.Preorder()).Find(row => row is Command<TState> && row.Key == key)
           let chord = layout.Keys.Find(key) | row.Keys
           select (View)new ShortcutField(Bounded(key, chord, (next, recorded) => next with { Keys = next.Keys.AddOrUpdate(key, recorded) }) with {
               Name = row.Name.IfNone(key.Identifier),
               Help = row.Help,
           });

    private Snapshot<TState> Closing(Snapshot<TState> snapshot, Seq<Row<TState>> rows) {
        HashSet<Key> kept = toHashSet(rows.Bind(static row => row.Preorder()).Choose(static row => row switch {
            Field<TState, bool> or Command<TState> or Display<TState> or Group<TState> => Option<Key>.None,
            Field<TState> field => Some(field.Property.Key),
        }));
        return snapshot with {
            Edited = (property, edit) => snapshot.Edited(property, edit).Bind(_ => when(edit.Phase == EditPhase.Commit && !kept.Contains(property.Key), unsearched).As()),
        };
    }
}
