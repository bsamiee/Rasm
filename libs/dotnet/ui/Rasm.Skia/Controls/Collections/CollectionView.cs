using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Controls.Navigation;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Motion;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SuperLinq;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IResults {
    public Option<IO<Unit>> First(BuildContext context);
}

public sealed record CollectionView<T>(Bound<Seq<T>> Items, Func<T, Item<T>> Face, Func<T, Key> Identity) : View.Component, IResults where T : notnull {
    private static readonly Key s_added = new Key.Named(nameof(Added));

    public Arrangement Arrangement { get; init; } = new Arrangement.List();
    public Option<Content<Seq<T>>> Arrival { get; init; }
    public Option<Func<T, float>> Estimate { get; init; }

    internal HashSet<Key> Selected { get; private init; }
    internal Option<Bound<SessionLayout>> Layout { get; private init; }
    internal QuantityFormat Format { get => field ?? Items.Format; private init; }

    // --- [FINDING]

    public Search Find { get; init; } = Search.Everything;
    public Option<Bound<string>> Query { get; init; }
    public Func<T, bool> Holds { get; init; } = static _ => true;
    public Option<Func<T, IndexEntry>> Indexed { get; init; }
    public Option<Func<T, Option<SearchMatch>>> Matched { get; init; }
    public Option<Func<T, SearchFact, IO<Unit>>> Followed { get; init; }

    // --- [CHOOSING]

    private Option<(Option<Key> Lead, Func<T, IO<Unit>> Pick)> Picking { get; init; }

    public Option<Bound<Selection>> Chosen {
        get => Picking.IsNone ? field : SelectionFor(key => Contents(Items.Format).Rowed().Find(key));
        init => (field, Picking) = (value, None);
    }

    public bool ToggleOnPress { get; init; }
    public Option<Key> Hover { get; init; }
    public Option<Func<Option<T>, IO<Unit>>> Hovered { get; init; }
    public Option<Func<T, IO<Unit>>> Activated { get; init; }
    public Option<Func<HashSet<Key>, IO<Unit>>> Viewed { get; init; }

    // --- [EDITING]

    public bool Ordered { get; init; } = true;
    public bool Removable { get; init; } = true;
    public Option<IO<Unit>> Added { get; init; }
    public Option<Func<T, Edit<string>, IO<Unit>>> Renamed { get; init; }
    public Option<Func<Seq<Seq<T>>, DataTransfer>> Lifted { get; init; }
    public Option<Func<Seq<T>, Func<EditPhase, IO<bool>>>> Carried { get; init; }
    public Option<Drop> Dropped { get; init; }
    public Option<Func<Seq<Key>, Key, DropPosition, Fin<IO<Unit>>>> Moved { get; init; }
    public Option<IO<Unit>> Cancelled { get; init; }
    public bool Disabled { get; init; }

    // --- [NESTING]

    public Option<Func<T, Seq<T>>> Children { get; init; }
    public Option<Func<T, Seq<T>, Fin<T>>> WithChildren { get; init; }
    public bool ScopeDescendants { get; init; }
    public Option<Bound<HashSet<Key>>> Open { get; init; }
    public Option<Func<T, Key>> Grouped { get; init; }
    public Option<Func<Key, Seq<T>, View>> GroupFace { get; init; }

    // --- [TABLE]

    public Option<Seq<Column<T>>> Columns { get; init; }
    public Option<Bound<Seq<(Key Column, ListSortDirection Direction)>>> Sort { get; init; }
    public Option<Bound<Seq<ColumnLayout>>> ColumnLayouts { get; init; }
    public Option<Bound<HashMap<Key, float>>> Sized { get; init; }

    // --- [PICTURES]

    public Factor Aspect { get; init; } = Factor.Unit;
    public Option<Func<T, TrackSpan>> Span { get; init; }
    public Option<Func<T, Factor>> Proportion { get; init; }
    public Option<ImageComparison> Compared { get; init; }
    public Option<Func<T, ImageRegistration>> Registration { get; init; }
    public Option<Func<T, float>> Weight { get; init; }
    public Option<Func<Seq<(T Item, float Start, float End)>, View>> Track { get; init; }
    public Option<TrackMotion> Motion { get; init; }
    public Option<NodaTime.Duration> Clock { get; init; }
    public bool Numbered { get; init; }
    public bool Follows { get; init; }

    // --- [DRAWING]

    internal Search Asked { get => field ?? Find.With(Query); private init; }
    private bool Outline => Arrangement is Arrangement.List or Arrangement.Form or Arrangement.Table;
    internal bool Hierarchical => Outline && Children.IsSome;
    internal Seq<(Key Column, ListSortDirection Direction)> Sorts => Sort.Bind(static sort => sort.Value).IfNone([]);

    private Option<(HashSet<Key> Keys, Option<Key> Owner)> Unfolded(Option<Bound<SessionLayout>> layout)
        => Open.Map<(HashSet<Key> Keys, Option<Key> Owner)>(static open => (open.Value.IfNone([]), None))
            || layout.Map<(HashSet<Key> Keys, Option<Key> Owner)>(held => (held.Value.Map(static saved => saved.Unfolded).IfNone([]), Key));

    public CollectionView<T> WithSelection(Option<Key> current, Func<T, IO<Unit>> pick)
        => this with { Chosen = None, Picking = Some((current, pick)) };

    private Option<Bound<Selection>> SelectionFor(Func<Key, Option<T>> find)
        => Picking.Map(choice => Bound.OnCommit<Selection>(Items.Key, Items.Name, new Selection.One(choice.Lead),
            selection => selection.Lead.Bind(find).Map(choice.Pick).IfNone(unitIO)));

    private bool Toggles => ToggleOnPress || Arrangement is Arrangement.List { ExpandSelection: true }
        || (Arrangement is Arrangement.Sheets && Chosen.Bind(static bound => bound.Value).Exists(static held => held is Selection.Many));

    Option<IO<Unit>> IResults.First(BuildContext context)
        => Disabled ? None : First(() => Contents(Items.Formatted(context.Format), context.Layout.Filter(static held => held.Settable)).First());

    private Option<IO<Unit>> First(Func<Option<(Key Key, T Value)>> result)
        => (Activated || Picking.Map(static choice => choice.Pick)).Match(
            Some: run => result().Map(item => IO.pure(item.Value).Bind(run)),
            None: () => from bound in Chosen
                        where bound.Settable
                        from item in result()
                        select Choosing(bound, item.Key));

    private IO<Unit> Choosing(Bound<Selection> bound, Key key)
        => bound.Edited(new Edit<Selection>(EditPhase.Commit,
            selection => selection.Changed(Toggles && selection is Selection.Many ? SelectionChange.Toggle : SelectionChange.Replace, key)));

    public override View Build(BuildContext context) {
        Option<Bound<SessionLayout>> layout = context.Layout.Filter(static held => held.Settable);
        CollectionContents<T> contents = Contents(Items.Formatted(context.Format), layout);
        CollectionRows<T> rows = context.Remembered(contents, static held => held.Rowed());
        Option<Bound<Selection>> chosen = SelectionFor(rows.Find) || Chosen;
        CollectionView<T> shown = Disabled ? this with {
            Items = Items with { Settable = false },
            Hovered = None,
            Followed = None,
            Added = None,
            Cancelled = None,
        } : this;
        View drawn = (shown with {
            Asked = contents.Asked,
            Layout = layout,
            Moved = Outline ? Moved : None,
            Format = contents.Format,
            Chosen = chosen,
            Selected = toHashSet(Selection.Of(chosen).Ordered),
        }).Populated(context, contents, rows);
        View mixed = Items.Mixed ? drawn.WithState(StyleState.Mixed) : drawn;
        return Disabled ? Query.Above(mixed.WithState(StyleState.Disabled)) : Query.Above(mixed, Some(Submitted));

        IO<Unit> Submitted(string text)
            => First(() => Arrangement is Arrangement.Tabs || Query.Bind(static query => query.Value) == Some(text)
                ? rows.First : (contents with { Asked = Find.With(text) }).First()).IfNone(unitIO);
    }

    // --- [ARRANGEMENT]

    internal View Arriving(CollectionRows<T> rows, Func<View> drawn) {
        return Arrival.Map(content => content.Drawn(_ => Found())).IfNone(Found);

        View Found() => (rows.Rows.IsEmpty ? Query.Unfound(Format.Culture) : None).IfNone(drawn);
    }

    private CollectionContents<T> Contents(QuantityFormat format, Option<Bound<SessionLayout>> layout = default) {
        CollectionContents<T> contents = new(Face, Identity, Holds, Arrangement is Arrangement.Tabs ? Search.Everything : Asked, format) {
            Indexed = Indexed,
            Matched = Matched,
            Weight = Arrangement is Arrangement.Frames ? Weight : None,
            Children = Outline ? Children : None,
            ScopeDescendants = ScopeDescendants,
            Grouped = Outline || Arrangement is Arrangement.Gallery or Arrangement.Sheets ? Grouped : None,
            Unfolded = Hierarchical || Grouped.IsSome ? Unfolded(layout) : None,
            Items = Arrival.Map(static content => content.Current).IfNone(Items.Value).IfNone([]),
        };
        return Arrangement is Arrangement.Table ? Tabled() : contents;

        CollectionContents<T> Tabled() {
            Seq<Column<T>> fields = Columns.IfNone(static () => Group.Derived<T>().Bind(static group =>
                toSeq(SuperEnumerable.TraverseDepthFirst<Row<T>>(group, static row => row is Group<T> nested ? nested.Rows : []).OfType<Field<T>>()))
                .Map(static leaf => new Column<T>(leaf)).Strict());
            HashMap<Key, Column<T>> byKey = Keyed.Index(fields.Map(static column => (column.Key, column)));
            return contents with {
                Fields = fields,
                Shown = toSeq(Table<T>.Placed(ColumnLayouts.Bind(static layout => layout.Value).IfNone([]), fields)
                    .Filter(static layout => !layout.Hidden).Map(layout => (Column: byKey[layout.Column], Layout: layout))
                    .OrderByDescending(static held => held.Layout.Pinned)).Strict(),
                Sorts = Sorts.Choose(sort => byKey.Find(sort.Column).Map(column => (Column: column, sort.Direction))).Strict(),
            };
        }
    }

    private View Populated(BuildContext context, CollectionContents<T> contents, CollectionRows<T> rows) {
        return Arrangement is Arrangement.Table ? Drawn() : Arriving(rows, Drawn);

        View Drawn() => Arrangement switch {
            Arrangement.List list => new ListRows<T>(this, rows, list).Build(context),
            Arrangement.Form => new ListRows<T>(this, rows, new Arrangement.List { Height = Sizing.Fill, ScrollChosenIntoView = true }).Build(context),
            Arrangement.Frames frames => new Filmstrip<T>(this, rows, context).Build(frames),
            Arrangement.Sheets sheets => new Sheets<T>(this, rows, sheets).Build(context),
            Arrangement.Gallery gallery => new Gallery<T>(this, rows, gallery).Build(context),
            Arrangement.Icons => Segmented(rows, static item => item.Face.Lined(TypeRole.Label, compact: true) with {
                Behavior = Behavior.None with { Help = CommandAppearance.HelpTip(item.Face.Name) },
            }),
            Arrangement.Line or Arrangement.Sentence => Segmented(rows, static item => item.Faced()),
            Arrangement.Tabs tabs => Chosen.Match(Some: chosen => {
                Interaction.Choose choose = Chooser(rows);
                return new Tabs(rows.Rows.Map(row => {
                    ItemViews<T> item = new(this, rows, row);
                    return new Destination(row.Key, new Item<Key>(item.Face.Name) {
                        Section = item.Face.Section,
                        Note = item.Face.Note,
                        Appearance = item.Face.Appearance,
                        Omitted = item.Face.Omitted,
                        Progress = item.Face.Progress,
                        Pinned = item.Face.Pinned,
                        Terms = item.Face.Terms,
                    }, () => item.Body.IfNone(Empty));
                }), chosen.Focused(held => held.Lead || rows.Keys.Head, static (_, key) => new Selection.One(Some(key)))) {
                    Axis = tabs.Axis,
                    Labels = tabs.Labels,
                    Order = choose.Order,
                    Ordered = choose.Ordered,
                    Removable = choose.Removable,
                    Hovered = choose.Hovered,
                    Activated = choose.Activated,
                };
            }, None: () => Segmented(rows, static item => item.Faced())),
            Arrangement.Table => new Table<T>(this, rows, contents.Fields, contents.Shown).Grown(),
        };
    }

    private View Segmented(CollectionRows<T> rows, Func<ItemViews<T>, View> faced)
        => Chooser(rows).Segmented(PhysicalAxis.Horizontal, Items.Name, rows.Rows.Map(row => {
            ItemViews<T> item = new(this, rows, row);
            View face = faced(item);
            return (row.Key, face with {
                Behavior = face.Behavior with { Menu = item.Menu },
                Accessibility = new() { Label = item.Face.Name, Help = item.Help },
            });
        }), Transfers(rows));

    // --- [LINES]

    internal List Windowed(CollectionRows<T> rows, Func<OutlineRow<CollectionItem<T>>, bool, View> draw,
        Func<OutlineRow<CollectionItem<T>>, bool, float> estimate, float fallback)
        => Lined(rows.Sections.Map(static section => (section, section.Rows.Map(static row => row.Key))),
            key => rows.ByKey.Find(key).Map(entry => draw(entry.Row, rows.Ends.Contains(key))),
            key => rows.ByKey.Find(key).Map(entry => Estimate.Map(read => read(entry.Row.Item.Value)).IfNone(() => estimate(entry.Row, rows.Ends.Contains(key)))), fallback);

    internal List Lined(Seq<(CollectionSection<T> Section, Seq<Key> Lines)> sections,
        Func<Key, Option<View>> draw, Func<Key, Option<float>> estimate, float fallback) {
        Seq<(Option<View> Heading, Seq<Key> Lines)> headed = sections.Map(held => (Heading(held.Section), held.Lines)).Strict().Add((Addition, []));
        HashMap<Key, View> extras = Keyed.Index(headed.Choose(static section => section.Heading).Choose(static view => view.Key.Map(key => (key, view))));
        return new List(PhysicalAxis.Vertical, headed.Bind(static section => section.Heading.Bind(static view => view.Key).ToSeq() + section.Lines).Strict(),
            key => (draw(key) || extras.Find(key)).IfNone(Empty)) {
            Estimate = Some<Func<Key, float>>(key => estimate(key).IfNone(fallback)),
            Width = Sizing.Fill,
        };
    }

    internal Option<View> Heading(CollectionSection<T> section)
        => section.Heading.Map<View>(heading => new Flex(PhysicalAxis.Horizontal, [
            .. heading.Group.Map(key => Buttons.Disclosure(section.Open, Toggling(key), key, heading.Name)).ToSeq(),
            .. (from key in heading.Group from draw in GroupFace select Seq(draw(key, section.Found))).IfNone(() => [
                new Text(heading.Name) { Role = TypeRole.Label, MaxLines = 1 },
                CommandAppearance.Badge(Format.Culture.Figure(section.Found.Count, "N0")),
            ]),
        ]) {
            Key = new Key.Named(nameof(StyleRole.Section)).Under(heading.Group.IfNone(() => new Key.Named(heading.Name))),
            Align = UnitPoint.Leading,
            Style = StyleRole.Header,
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content) { Sticks = PhysicalAxis.Vertical },
            Accessibility = new() {
                Role = AccessibilityRole.Heading,
                Label = heading.Name,
                Help = Readout.Words.Write(Format.Culture, "Item.Count", ("count", section.Found.Count)),
                Expanded = heading.Group.Map(_ => section.Open),
            },
        });

    internal Option<View> Addition
        => Added.Map<View>(add => Buttons.Pressable([new Layers { Style = StyleRole.Add }], Some<Interaction>(new Interaction.Press(_ => add)),
            new AccessibilityProperties { Label = Readout.Words.Write(Format.Culture, "Add") }, role: StyleRole.ListRow) with { Key = s_added });

    // --- [CHOICE]

    internal Option<IO<Unit>> Removing(OutlineRow<CollectionItem<T>> row)
        => Removable && Items.Settable && (row.Depth is 0 || WithChildren.IsSome) && !row.Item.Index.Pinned
            ? Some(Items.Edited(new Edit<Seq<T>>(EditPhase.Commit, items => Rewritten(items, [row.Path], static _ => Option<T>.None)))) : None;

    internal Behavior Transfers(CollectionRows<T> rows) {
        return Behavior.None with {
            Lift = Moved.IsSome || Lifted.IsSome || Carried.IsSome ? Some(Lift.Of(Payload) with {
                Outside = Carried.Map<Func<Seq<Key>, Func<EditPhase, IO<bool>>>>(carry => moving => carry(moving.Choose(rows.Find).Strict())),
            }) : None,
            Drop = Dropped,
        };

        DataTransfer Payload(Seq<Key> moving) {
            Seq<OutlineRow<CollectionItem<T>>> held = moving.Choose(rows.ByKey.Find).Map(static entry => entry.Row);
            return Lifted.Map(lift => lift(held.Map(static row => row.Above.Add(row.Item).Map(static part => part.Value)).Strict()))
                .IfNone(() => new CarriedItems(held.Map(static row => row.Path).Strict()) { Values = held.Map<object>(static row => row.Item.Value).Strict() });
        }
    }

    internal Option<Drop> Receiving(CollectionRows<T> rows, Key target)
        => Moved.Map(moved => Drop.Of<CarriedItems>((items, _, position) => moved(
            items.Paths.Filter(static path => !path.IsEmpty).Map(path => Keyed.Address(path, ScopeDescendants)).Strict(), target, position)) with {
            Nests = Hierarchical,
            Own = Some<Func<Seq<Key>, DropPosition, Option<Fin<IO<Unit>>>>>((keys, position) => Some(keys.Filter(rows.ByKey.ContainsKey).Strict())
                .Filter(static own => !own.IsEmpty).Map(own => moved(own, target, position))),
        });

    internal AccessibilityProperties CollectionSpeech(Interaction.Choose choose, AccessibilityRole role, PhysicalAxis axis)
        => new() {
            Role = role,
            Label = Items.Name,
            Orientation = axis,
            SetSize = choose.Keys.Count,
            MultiSelectable = choose.Chosen.IsSome && choose.Current is Selection.Many,
        };

    internal Interaction.Choose Chooser(CollectionRows<T> rows) {
        bool ordered = Ordered && Moved.IsNone && !Hierarchical && !rows.Ranked;
        bool removable = Removable && (!Hierarchical || WithChildren.IsSome);
        bool rearranges = Items.Settable && !Hierarchical && (ordered || removable);
        return rows.Choice with {
            Chosen = Chosen,
            Hovered = Hovered.Map<Func<Option<Key>, IO<Unit>>>(hover => key => hover(key.Bind(rows.Find))),
            Activated = Activated.Map<Func<Key, IO<Unit>>>(activate => key => IO.lift(rows.Find(key).ToFin(Fault.Of(SkiaReason.Missing, key))).Bind(activate)),
            Order = rearranges ? Some(Ordering(rows.Choice.Members.Value)) : None,
            Ordered = ordered,
            Removable = removable,
            Toggles = Toggles,
            Pinned = rearranges ? toHashSet(rows.Rows.Filter(static row => row.Item.Index.Pinned).Map(static row => row.Key)) : [],
            Viewed = Viewed,
        };

        Bound<Seq<Key>> Ordering(HashSet<Key> window)
            => Items.Focused(items => Some(items.Map(Identity).Filter(window.Contains).Distinct().Strict()),
                (items, keys) => Keyed.Reordered(items, Identity, window, keys));
    }

    // --- [ITEMS]

    internal Snapshot<T> Targets(OutlineRow<CollectionItem<T>> row, Option<CollectionRows<T>> selection = default) {
        Seq<OutlineRow<CollectionItem<T>>> targets = selection.Filter(_ => Selected.Contains(row.Key) && Arrangement is not (Arrangement.Sheets or Arrangement.List { ExpandSelection: true }))
            .Map(rows => rows.Rows.Filter(held => Selected.Contains(held.Key)).Strict()).IfNone([row]);
        Seq<Seq<Key>> paths = targets.Map(static row => row.Path).Strict();
        bool settable = Items.Settable && paths.ForAll(path => path.Count is 1 || WithChildren.IsSome);
        return new(targets.Map(static held => held.Item.Value), (property, edit) => settable
            ? Items.Edited(edit.Lifted<Seq<T>>((items, change) => Rewritten(items, paths, item => change(item).Map(Some))))
            : IO.fail<Unit>(Fault.Of(EditingReason.ReadOnly, property.Key))) {
            Format = Format,
            Locked = settable ? [] : [new Key.Path([])],
        };
    }

    private Fin<Seq<T>> Rewritten(Seq<T> items, Seq<Seq<Key>> paths, Func<T, Fin<Option<T>>> change)
        => OutlineRow<T>.Rewritten(items, paths, Identity, from read in Children from write in WithChildren select (read, write), change);

    // --- [FOLDING]

    internal bool Opened(Key key) => Unfolded(Layout).Exists(held => held.Keys.Contains(held.Owner.Map(key.Under).IfNone(key)));

    internal Option<IO<Unit>> Toggling(Key key, bool body = false)
        => body switch {
            false when !Asked.Terms.IsEmpty => None,
            true when Arrangement is Arrangement.List { ExpandSelection: true } => Chosen.Filter(static bound => bound.Settable).Map(bound => Choosing(bound, key)),
            _ => Open.Map(open => Keyed.Toggled(open, key)).IfNone(() => Layout.Map(layout => layout.Unfolded(Unfolding(key)))
                .Map(static unfolded => unfolded.Write(EditPhase.Commit, !unfolded.Value.IfNone(noneValue: false)))),
        };

    internal Key Unfolding(Key key) => Key.Map(key.Under).IfNone(key);
}
