using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Interactions;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct PointerPoint(Vector2 At, NodaTime.Duration Time) {
    public Option<Stylus> Stylus { get; init; }
}

[Description("How people drag grips below a view, stated by a theme, a panel or one control")]
public sealed record DragStyle : Monoid<DragStyle> {
    public static DragStyle Empty { get; } = new();

    [Description("How much slower a grip goes while Option is held")]
    public Option<Factor> Fine { get; init; }
    [Description("Whether a drag lands on the grid. Shift turns it the other way")]
    public Option<bool> Snaps { get; init; }

    public DragStyle Combine(DragStyle rhs) => new() { Fine = rhs.Fine | Fine, Snaps = rhs.Snaps | Snaps };
}

public closed record Interaction {

    // --- [PRESSING]

    public sealed record Press(Func<SKRect, IO<Unit>> Run) : Interaction {
        [Description("How long a held press waits before it runs again")]
        public Option<NodaTime.Duration> Repeats { get; init; }
        [Description("Runs at each repeat in place of the press")]
        public Option<Func<SKRect, IO<Unit>>> RepeatAction { get; init; }
        [Description("Runs when the press is let go outside, or taken away")]
        public Option<IO<Unit>> Cancelled { get; init; }
        public Option<Func<SKRect, IO<Unit>>> Secondary { get; init; }
        public Option<IO<Unit>> Reset { get; init; }
        public Option<IO<Unit>> Delete { get; init; }
        [Description("Runs at a double press, in place of the second press")]
        public Option<Func<SKRect, IO<Unit>>> Activated { get; init; }
        [Description("Runs with true as the press starts and with false however it ends")]
        public Option<Func<bool, IO<Unit>>> Held { get; init; }

        internal Reply Holding(SKRect bounds, Func<SKPoint, bool> hits)
            => new([], Some(new Track(_ => Holding(bounds, hits),
                gesture => gesture is Gesture.Press press && hits(press.Pointer) ? [Run(bounds)] : Cancelled.ToSeq(),
                Cancelled.ToSeq)));

        internal Option<Func<SKRect, IO<Unit>>> Answer(InputAction act)
            => act.SwitchPartially(
                this,
                @default: static (held, action) => action.Activates
                    ? Some<Func<SKRect, IO<Unit>>>(bounds => held.Held.Map(static hold => hold(true) >> hold(false)).IfNone(unitIO) >> held.Run(bounds)) : None,
                showMenu: static held => held.Secondary,
                reset: static held => held.Reset.Map<Func<SKRect, IO<Unit>>>(static run => _ => run),
                delete: static held => held.Delete.Map<Func<SKRect, IO<Unit>>>(static run => _ => run));
    }

    // --- [CHOOSING]

    public sealed record Choose(Seq<Key> Keys, Option<Bound<Selection>> Chosen = default) : Interaction {
        public Seq<Key> Keys {
            get;
            init {
                field = value;
                Members = new(() => toHashSet(value));
            }
        } = Keys;

        [Description("Runs at a double press or Return on an item. Without a selection to change, one press does")]
        public Option<Func<Key, IO<Unit>>> Activated { get; init; }
        [Description("The item arrow keys start from and the view scrolls to, before the selection says")]
        public Option<Key> Anchor { get; init; }
        [Description("Items that neither move nor go")]
        public HashSet<Key> Pinned { get; init; }
        [Description("The row of a list that holds an item, where a row holds several")]
        public Func<Key, Key> Entry { get; init; } = static key => key;
        [Description("Every press adds an item or takes it away, as in a set of toggles")]
        public bool Toggles { get; init; }
        [Description("A press or Return commits and closes the menu or popover the items are in. Until then arrow keys only preview, and closing it takes that back")]
        public bool Picks { get => field || (Activated.IsSome && Choosing.IsNone); init; }
        [Description("The order of the items, written as a person drags or deletes them")]
        public Option<Bound<Seq<Key>>> Order { get; init; }
        public bool Ordered { get; init; } = true;
        public bool Removable { get; init; }
        public Option<Func<Option<Key>, IO<Unit>>> Hovered { get; init; }
        [Description("Runs with the items in sight as they change")]
        public Option<Func<HashSet<Key>, IO<Unit>>> Viewed { get; init; }
        public HashSet<Key> Highlighted { get; init; }
        [Description("The shape a drag from between the items draws around them")]
        public Marquee Marquee { get; init; } = Marquee.Box;

        internal Lazy<HashSet<Key>> Members { get; private init; } = new(() => toHashSet(Keys));

        internal bool Reveal { get; init; } = true;

        internal Selection Current => Selection.Of(Chosen);

        internal Option<Bound<Selection>> Choosing => Chosen.Filter(static bound => bound.Settable);

        internal Option<Bound<Seq<Key>>> Reordering => Order.Filter(order => Ordered && order.Settable);

        private AccessibilityRole Composite
            => Current switch {
                Selection.One => AccessibilityRole.RadioGroup,
                Selection.Many => AccessibilityRole.List,
            };

        [Description("Draws the items in a container of the caller's, which marks each with the function it gets")]
        public View Drawn(Func<Func<View, Key, View>, View> content) {
            Func<View, Key, View> mark = Marks(StyleRole.ListRow);
            View held = content((node, key) => Members.Value.Contains(key) ? mark(node, key) : mark(node, key).WithState(StyleState.Disabled));
            return held with { Behavior = held.Behavior with { Interaction = this }, Accessibility = held.Accessibility.Combine(new() { Role = Composite }) };
        }

        [Description("Draws the items in a list that builds only those in sight")]
        public View.List Listed(PhysicalAxis axis, Func<Key, View> element) {
            Func<View, Key, View> mark = Marks(None);
            return new View.List(axis, Keys, key => mark(element(key), key)) {
                Behavior = Behavior.None with { Interaction = this },
                Accessibility = new() { Role = Composite },
            };
        }

        private Func<View, Key, View> Marks(Option<StyleRole> row) {
            HashSet<Key> selected = toHashSet(Current.Ordered);
            AccessibilityRole role = Composite.Owns.IfNone(AccessibilityRole.Radio);
            return (node, key) => node with {
                Key = key,
                Style = node.Style with {
                    Role = node.Style.Role | row,
                    States = node.Style.States
                        .Union(selected.Contains(key) ? [StyleState.Chosen] : [])
                        .Union(Highlighted.Contains(key) ? [StyleState.Highlighted] : []),
                },
                Accessibility = node.Accessibility.Combine(new() { Role = role }),
            };
        }
    }

    // --- [DRAGGING]

    public abstract record Drag : Interaction {
        public Option<Bound<Selection>> Chosen { get; init; }
        [Description("The shape a drag from between the grips draws around them. Without one, that press places a grip")]
        public Option<Marquee> Marquee { get; init; }
        public Func<Key, Vector2, View> Face { get; init; } = static (_, _) => new View.Layers { Style = StyleRole.Handle };
        public Func<Key, Option<Vector2>> Span { get; init; } = static _ => None;
        public Option<CursorShape> Ground { get; init; }
        [Description("With grips to choose, arrow keys go to the next one that way and choose it, Shift adds it, and Command moves a grip")]
        public bool Walks { get; init; }
        [Description("Places a grip catches on, beside the default of the value and the other grips")]
        public Seq<Vector2> Detents { get; init; } = [];
        [Description("How far a value moves as the pointer does, where the plane does not say. The function gets how far the pointer went along each axis of the plane, in points")]
        public Option<Func<Vector2, Vector2>> Travel { get; init; }
        public Option<Func<SKRect, IO<Unit>>> Activated { get; init; }
        [Description("Whether the drag arranges the interface itself, so the pane around it stays as it is")]
        public bool Arranges { get; init; }

        private protected Drag() { }

        internal Selection Selected => Selection.Of(Chosen);

        internal Option<Bound<Selection>> Choosing => Chosen.Filter(static chosen => chosen.Settable);

        internal Option<Marquee> Encloses => Marquee.Filter(_ => Choosing.IsSome);

        public abstract View Drawn(PlotPlane plane, params Seq<View> ground);

        internal abstract Option<GripDrag> On(HitTarget aim);
    }

    public sealed record Drag<T>(Bound<T> Value, Grips<T> Grips) : Drag where T : notnull {
        public override View Drawn(PlotPlane plane, params Seq<View> ground) {
            HashSet<Key> selected = toHashSet(Selected.Ordered);
            Option<(PhysicalAxis Along, Axis Axis)> track = GripDrag.Single(plane);
            View handles = new View.Plotted(plane, Value.Value.Map(Grips.Read).IfNone([]).Map(grip => new Positioned(grip.At, Gripped(grip)) { Span = Span(grip.Key) })) {
                Key = Slots.Grips,
            }.Grown();
            return new View.Plotted(plane, ground.Map<Positioned>(node => Changed(node)).Add(handles)) {
                Behavior = Behavior.None with { Interaction = Value.Settable ? Some<Interaction>(this) : None },
                Style = ElementStyle.None with { States = Value.Settable ? [] : [StyleState.Disabled] },
            };

            View Changed(View node) => Value.Changed ? node.WithState(StyleState.Changed) : node;

            View Gripped(Grip grip) {
                View face = Changed(Face(grip.Key, grip.At));
                return face with {
                    Key = grip.Key,
                    Style = face.Style with {
                        Role = face.Style.Role | Some(StyleRole.Handle),
                        States = selected.Contains(grip.Key) ? face.Style.States.TryAdd(StyleState.Chosen) : face.Style.States,
                    },
                    Accessibility = face.Accessibility.Combine(new() {
                        Role = track.IsSome ? AccessibilityRole.Slider : AccessibilityRole.Handle,
                        Label = Value.Name,
                        Help = Value.Help,
                    }),
                };
            }
        }

        internal override Option<GripDrag> On(HitTarget aim)
            => from current in Value.Value.Filter(_ => Value.Settable)
               from frame in aim.Frame
               select (GripDrag)new GripDrag<T>(this, current, aim, frame);
    }

    // --- [NAVIGATING]

    public sealed record Navigate(Bound<PlotPlane> Plane) : Interaction {
        public HashSet<PhysicalAxis> Free { get; init; } = toHashSet(PhysicalAxis.Items);
        public Option<PlotPlane> Bounds { get; init; }
        [Description("Whether a drag draws the box to zoom to, in place of panning")]
        public bool Boxed { get; init; }
        [Description("The least and most the plane magnifies, counted from its default")]
        public (float Least, float Most) Magnification { get; init; } = (0f, float.PositiveInfinity);
        [Description("Units of the plane for each point at its natural size, which a double press takes in turn with the default")]
        public Option<Vector2> Natural { get; init; }
        [Description("How much one notch of the wheel or one press of a button magnifies")]
        public Factor Notch { get; init; } = Factor.Create(1.2f);

        internal Option<PlotWindow> Window
            => Plane.Value.Filter(_ => Plane.Settable).Map(plane => new PlotWindow(this, plane)).Filter(static window => !window.Movable.IsEmpty);

        [Description("Buttons that zoom in, zoom out and go back to the default")]
        public View Zooms
            => new View.Adaptive(context => {
                Messages words = Messages.Of(typeof(View).Assembly);
                CultureInfo culture = context.Format.Culture;
                return new View.Flex(PhysicalAxis.Horizontal,
                    Button(StyleRole.Add, "Zoom.In", Moved(static window => window.Stepped(-1))),
                    Button(StyleRole.Subtract, "Zoom.Out", Moved(static window => window.Stepped(1))),
                    Button(StyleRole.Revert, "Zoom.Reset", Window.Bind(_ => Plane.Restored) || Moved(static window => window.Reset))) {
                    Style = StyleRole.Hud,
                    Accessibility = new() { Role = AccessibilityRole.Toolbar, Label = words.Write(culture, "Zoom"), Orientation = PhysicalAxis.Horizontal },
                };

                View Button(StyleRole glyph, string label, Option<IO<Unit>> run)
                    => new View.Layers(new View.Layers { Style = new(glyph) }) {
                        Style = new(StyleRole.Button) { States = run.IsSome ? [StyleState.Borderless] : [StyleState.Borderless, StyleState.Disabled] },
                        Behavior = Behavior.None with { Interaction = run.Map<Interaction>(static effect => new Press(_ => effect)) },
                        Accessibility = new() { Role = AccessibilityRole.Button, Label = words.Write(culture, label) },
                    };
            });

        [Description("The whole plane with a brush over the part in view, which moves the view")]
        public View Overview(params Seq<View> content)
            => (Plane.Default || Plane.Value).Match(
                Some: rest => (View)new View.Plotted(rest, content.Add(new Brush(Plane with {
                    Settable = Window.IsSome,
                    Edited = edit => edit.Phase == EditPhase.Cancel ? Plane.Edited(edit)
                        : edit.From(Plane.Value).ToOption().Bind(next => new PlotWindow(this, Plane.Value.IfNone(next)).Showing(next))
                            .Map(plane => Plane.Write(edit.Phase, plane)).IfNone(unitIO),
                }).Drawn(rest)).Map<Positioned>(static node => node)) {
                    Style = StyleRole.Well,
                    BoxSizing = BoxSizing.Content with { Aspect = rest.Proportion },
                },
                None: static () => new View.Layers());

        [Description("A press that zooms out by a number of notches, or in where it is negative")]
        public Interaction Stepped(int notches) => new Press(_ => Moved(window => window.Stepped(notches)).IfNone(unitIO));

        private Option<IO<Unit>> Moved(Func<PlotWindow, Option<PlotPlane>> next)
            => Window.Bind(next).Filter(plane => Plane.Value != Some(plane)).Map(plane => Plane.Write(EditPhase.Commit, plane));

        internal Option<PlotNavigation> On(HitTarget aim)
            => Window.IsSome ? aim.Frame.Map(frame => new PlotNavigation(this, frame, aim.Owner.Layout.Styled(StyleRole.Handle)[LengthProperty.Extent])) : None;
    }

    // --- [TRACING]

    [Description("Draws freehand. The function gets the whole stroke so far, in units of the plane")]
    public sealed record Trace(Func<Seq<PointerPoint>, EditPhase, IO<Unit>> Drawn) : Interaction {
        [Description("Whether letting go joins the stroke to its start")]
        public bool Closed { get; init; }

        internal Option<Reply> Began(Gesture.Press press, HitTarget aim)
            => aim.Frame.Bind(frame => {
                Seq<PointerPoint> Projected(Seq<PointerPoint> trail)
                    => trail.Filter(static point => Figure.Placeable(point.At))
                        .Choose(point => frame.At(point.At).Filter(Figure.Placeable).Map(at => point with { At = at })).Strict();

                return new Tracking<(int Seen, Seq<PointerPoint> Points)>((0, []),
                    [Tracking<(int Seen, Seq<PointerPoint> Points)>.Observe(static state => state.Points, (phase, points) => Drawn(points, phase))],
                    CursorShape.Crosshair) {
                    Step = (_, last, next) => next is Gesture.Press traced
                        ? Some((traced.Trail.Count, traced.Trail.Count >= last.Seen
                            ? last.Points + Projected(traced.Trail.Skip(last.Seen)) : Projected(traced.Trail)))
                        : None,
                    Released = state => Closed && state.Points is [var first, _, _, ..] ? state with { Points = state.Points.Add(first) } : state,
                }.Began(press);
            });
    }

    // --- [TEXT]

    public sealed record Select(Bound<TextSelection> Selection) : Interaction {
        [Description("Whether the text can be selected but not copied")]
        public bool Secret { get; init; }
        [Description("Where this text starts in a longer one, so that a selection runs through several views")]
        public Option<int> Start { get; init; }

        internal Option<int> Located(string flow, string content)
            => Start.Match(
                Some: at => at >= 0 && at <= flow.Length && flow.AsSpan(at).StartsWith(content, StringComparison.Ordinal) ? Some(at) : None,
                None: () => string.Equals(flow, content, StringComparison.Ordinal) ? Some(0) : None);

        internal Option<TextSelection> Share(string content)
            => from flow in Selection.Value
               from at in Located(flow.Text, content)
               let end = at + content.Length
               let range = flow.Range
               where range.Start == range.End
                   ? range.Start >= at && range.Start <= end
                   : at < end && range.Start < end && range.End > at
               select new TextSelection(content, int.Clamp(flow.Anchor - at, 0, content.Length), int.Clamp(flow.Focus - at, 0, content.Length)) { Affinity = flow.Affinity };

        internal bool Includes(string content) => Start.IsSome && Selection.Value.Exists(flow => Located(flow.Text, content).IsSome);

        internal bool HasVisibleSlice(PaneTree tree) => Selection.Value.Exists(flow => Slices(tree, flow.Text).Head.IsSome);

        internal Seq<TextGeometry> Slices(PaneTree tree, string flow)
            => tree.Watching.Choose(node =>
                from part in node.View.Behavior.Interaction
                from sibling in part is Select { Start.IsSome: true } held && held.Selection.Key == Selection.Key ? Some(held) : None
                where sibling.Selection.Value.Exists(current => string.Equals(current.Text, flow, StringComparison.Ordinal))
                    && !node.Style.Phase.Has(StyleState.Disabled) && tree.Visible(node.Path).IsSome
                from written in node.TextNode
                from at in sibling.Located(flow, written.Written.Content)
                from leaf in TextGeometry.Of(tree, written, written.Typeset, at)
                select leaf);
    }

    public sealed record Enter(Bound<string> Text, TextRules Rules) : Interaction {
        public Option<Bound<TextSelection>> Selection { get; init; }
        public Option<Func<string, IO<Unit>>> Submitted { get; init; }
        [Description("Accepts, changes or refuses an entry. It also gets the text refused before, so that a second Return can accept it")]
        public Option<Func<string, Option<string>, Fin<string>>> Confirm { get; init; }
        public bool PreserveOnBlur { get; init; }
        public Option<IO<Unit>> Closed { get; init; }

        internal Option<TextEditorState> Editor { get; init; }

        internal Option<string> Unconfirmed { get; init; }

        internal TextEditorState Limited(TextEditorState state) => state with { Multiline = Rules.Lines > 1, MaxLength = Rules.Length };

        public Fin<string> Validate(string text, Option<string> pending = default) {
            TextEditorState limits = Limited(new TextEditorState(new TextSelection("")));
            string draft = limits.Normalized(text);
            return limits.Fits(draft)
                ? Text.Domain.Admitted(draft).Bind(admitted => Confirm.Map(check => check(admitted, pending.Map(limits.Normalized))).IfNone(admitted))
                : Fault.Of(SkiaReason.Range, draft);
        }
    }

    public sealed record Chord(Bound<Shortcut> Value) : Interaction {
        internal Seq<IO<Unit>> Dropped => [Value.Edited(new Edit<Shortcut>(EditPhase.Cancel, static held => held))];

        internal (Shortcut.Pressed Chord, Reply Reply) Struck(Shortcut.Pressed stroke, Option<Shortcut.Pressed> recorded) {
            Shortcut.Pressed chord = recorded.Map(held => held + stroke).IfNone(stroke);
            return (chord, Recording());

            Reply Recording() => new([Value.Write(EditPhase.Step, chord)], Some(new Track(_ => Recording(), _ => [Value.Write(EditPhase.Commit, chord)], () => Dropped)));
        }
    }

    // --- [FILES]

    public sealed record Browse(FileRules Rules, Option<string> Current, Func<string, IO<Unit>> Chosen) : Interaction;

    // --- [ANSWERS]

    internal static Reply Carried(IO<DataTransfer> lifted)
        => new([], Some(new Track(static _ => new Reply([], None), static _ => [], static () => []) { Lifted = Some((Keys: Seq<Key>(), Transfer: lifted)) }));

    internal Option<Reply> Began(Gesture gesture, HitTarget aim)
        => (this, gesture) switch {
            (Press press, Gesture.Press) => press.Holding(aim.Owner.Bounds, aim.Hits),
            (Choose choose, Gesture.Press press) => new KeyChoice(choose, aim).Began(press),
            (Drag drag, _) => drag.On(aim).Bind(held => held.Began(gesture)),
            (Navigate navigate, _) => navigate.On(aim).Bind(held => held.Began(gesture)),
            (Trace trace, Gesture.Press press) => trace.Began(press, aim),
            (Select select, Gesture.Press press) => FlowSelection.Of(select, aim).Bind(held => held.Began(press)),
            (Enter enter, Gesture.Press press) => new TextEntry(enter, aim).Began(press),
            (Chord or Browse, Gesture.Press) => new Reply([], None),
            (Press or Choose or Trace or Select or Enter or Chord or Browse, _) => None,
        };

    internal Option<Reply> Performed(Gesture gesture, HitTarget aim)
        => (this, gesture) switch {
            (Press press, Gesture.Perform perform) => press.Answer(perform.Action).Map(run => new Reply([run(aim.Owner.Bounds)], None)),
            (Choose choose, Gesture.Perform perform) => new KeyChoice(choose, aim).Performed(perform),
            (Drag drag, _) => drag.On(aim).Bind(held => held.Performed(gesture)),
            (Navigate navigate, _) => navigate.On(aim).Bind(held => held.Performed(gesture)),
            (Select select, Gesture.Perform or Gesture.EditText) => FlowSelection.Of(select, aim).Bind(held => held.Performed(gesture)),
            (Enter enter, _) => new TextEntry(enter, aim).Performed(gesture),
            (Chord chord, Gesture.Perform { Action: var act }) when act == InputAction.Cancel => new Reply(chord.Dropped, None),
            (Browse, Gesture.Perform { Action.Activates: true }) => new Reply([], None),
            (Press or Choose or Trace or Select or Chord or Browse, _) => None,
        };

    internal bool CanPerform(InputAction act, HitTarget aim)
        => this switch {
            Press press => press.Answer(act).IsSome,
            Choose choose => new KeyChoice(choose, aim).CanPerform(act),
            Drag drag => drag.On(aim).Exists(held => held.CanPerform(act)),
            Select { Secret: var secret } => act == InputAction.SelectAll || (act == InputAction.Copy && !secret),
            Enter enter => new TextEntry(enter, aim).CanPerform(act),
            Chord => act == InputAction.Cancel,
            Browse => act.Activates,
            Navigate or Trace => Performed(new Gesture.Perform(act), aim).IsSome,
        };

    internal Option<IO<Unit>> Activation(HitTarget aim)
        => this switch {
            Press { Activated: var run } => run.Map(activate => activate(aim.Owner.Bounds)),
            Drag { Activated: var run } => run.Map(activate => activate(aim.Owner.Bounds)),
            Choose choose => from run in choose.Activated from hit in new ChoiceTiles(choose, aim.Owner.Layout).Under(aim.Hit) select run(hit.Key),
            Navigate or Trace or Select or Enter or Chord or Browse => None,
        };

    [Description("Takes back what is only previewed as the popover it is in closes")]
    internal Option<IO<Unit>> Withdrawn => this is Choose { Picks: true, Choosing: var choosing } ? choosing.Map(static bound => bound.Edited(new Edit<Selection>(EditPhase.Cancel, static held => held))) : None;

    internal Option<CursorShape> Cursor(HitTarget aim, SKPoint at)
        => this switch {
            Press => aim.Owner.Layout.Style.Role == StyleRole.Link ? CursorShape.Pointer : CursorShape.Default,
            Choose choose => new KeyChoice(choose, aim).Cursor,
            Drag drag => drag.On(aim).Bind(held => held.Cursor(at)),
            Navigate navigate => navigate.On(aim).Map(static held => held.Cursor),
            Trace => aim.Frame.Map(static _ => CursorShape.Crosshair),
            Select => CursorShape.Text,
            Enter enter => enter.Text.Settable || !enter.Rules.Secret ? Some(CursorShape.Text) : None,
            Chord or Browse => CursorShape.Default,
        };

    internal bool RecordsTrail
        => this switch {
            Trace => true,
            Choose { Marquee: var marquee } => marquee == Marquee.Lasso,
            Drag { Encloses: var marquee } => marquee == Marquee.Lasso,
            Press or Navigate or Select or Enter or Chord or Browse => false,
        };

    [Description("Whether holding it changes a value, so that the pane around it can fade")]
    internal bool Edits => this is Drag { Arranges: false } or Press { Repeats.IsSome: true };

    // --- [ELEMENTS]

    internal HashSet<Seq<Key>> Offers(LayoutNode owner)
        => this switch {
            Choose choose => toHashSet(owner.Path.Cons(new ChoiceTiles(choose, owner).All.Map(static tile => tile.Layout.Path))),
            Drag => toHashSet(owner.Path.Cons(owner.Children.Find(static child => child.View.Key == Some(Slots.Grips))
                .Map(static layer => layer.Children.Map(static grip => grip.Path)).IfNone([]))),
            Press or Navigate or Trace or Select or Enter or Chord or Browse => [owner.Path],
        };

    internal Option<Seq<Key>> Revealed(LayoutNode layout)
        => this switch {
            Choose choose => new ChoiceTiles(choose, layout).Lead,
            Drag { Selected.Lead: var lead } => lead.Map(key => layout.Path.Add(Slots.Grips).Add(key)),
            Press or Navigate or Trace or Select or Enter or Chord or Browse => None,
        };

    internal Seq<IO<Unit>> Watched(Option<HoverState> before, HoverState after)
        => this switch {
            Choose choose => new ChoiceTiles(choose, after.Layout).Reported(before, after),
            Press or Drag or Navigate or Trace or Select or Enter or Chord or Browse => [],
        };
}
