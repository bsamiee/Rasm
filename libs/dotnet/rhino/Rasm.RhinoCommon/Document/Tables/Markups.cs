using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Document.Tables;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MarkupState(StateName Name, RhinoView Source, Seq<GeometryPair> Geometry) : NamedState(Markups.Table, Name) {
    internal override IO<NamedWrite> Save(RhinoDoc doc)
        => from ended in Markups.Ended(doc)
           from prior in IO.lift(() => Conversions.Present(doc.Markups.Find(Name)))
           from saved in prior.Match(Some: index => Replaced(doc, index), None: () => Created(doc))
           select NamedWrite.Undoable;

    private IO<Unit> Created(RhinoDoc doc)
        => IO.lift(() => Conversions.Required(Conversions.Present(
                doc.Markups.Create(Source, Geometry.Map(static pair => pair.Geometry), Geometry.Map(static pair => pair.Attributes.ValueUnsafe())))))
            .Bind(index => Markups.Named(doc, index, Name)).Map(unit);

    private IO<Unit> Replaced(RhinoDoc doc, int index)
        => (from shown in use(() => new ViewInfo(Source.ActiveViewport))
            from held in Markups.Hold(doc)
            from saved in (
                from opened in Products.Accepted(() => doc.Markups.Edit(index))
                from viewed in Products.Accepted(() => doc.Views.ActiveView.ActiveViewport.PushViewInfo(shown, includeTraceImage: true))
                from stale in IO.lift(() => Conversions.Rows(doc.Markups.GetActiveObjectIds()))
                from cleared in IO.lift(() => Fault.Unless(doc.Objects.Delete(stale, quiet: true) == stale.Count, RhinoReason.Declined, (string)Name))
                from drawn in Geometry.MapM(pair => pair.Add(doc, None, reference: false))
                from stored in Products.Accepted(doc.Markups.Save)
                select stored).Finally(held.Undone)
            select saved).Bracket();
}

public sealed record MarkupRestore(StateName Name) : NamedRestore(Markups.Table, Name) {
    internal override IO<NamedWrite> Restore(RhinoDoc doc)
        => from index in Markups.Index(doc, Name)
           from held in Markups.Hold(doc)
           from viewed in held.OrUndo(Products.Accepted(() => doc.Markups.View(index)))
           select held;
}

// --- [TABLES] --------------------------------------------------------------------------

public sealed class MarkupRows : Table<Markup> {
    private MarkupRows() { }

    public static MarkupRows Table { get; } = new();

    protected override RhinoDocCommonTable<Markup> Host(RhinoDoc doc) => doc.Markups;

    protected override Markup Fresh() => new();

    protected override Markup Copy(Markup live) => new(live);

    protected override string FreeName(RhinoDoc doc) => doc.Markups.GetUnusedMarkupName();

    protected override int Insert(RhinoDoc doc, Markup row) => doc.Markups.Add(row);

    protected override Option<Func<RhinoDoc, Markup, int>> Reference => Some<Func<RhinoDoc, Markup, int>>(static (doc, row) => doc.Markups.AddReferenceMarkup(row));

    protected override bool Write(RhinoDoc doc, Markup row, int index) => doc.Markups.Modify(row, index, quiet: true);
}

public sealed class Markups : NamedTable {

    // --- [ROWS]

    private Markups() : base(Rows.Names<Markup>()) { }

    public static Markups Table { get; } = new();

    private static HostEvent<Option<uint>> Edited { get; } =
        ReadModel.Marks(Subscriptions.On<MarkupTableEventArgs>(static h => RhinoDoc.MarkupTableEvent += h, static h => RhinoDoc.MarkupTableEvent -= h).Documents(static args => args.Document));

    public override Seq<HostEvent<Option<uint>>> Marks => [Edited];

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc)
        => IO.lift(() => MarkupRows.Table.Live(doc).Filter(static row => !row.IsReference && Conversions.Present(row.Name).IsSome).Map(Entry).Strict());

    protected internal override IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name)
        => Index(doc, entry.Name).Bind(index => Named(doc, index, name)).Map(static _ => NamedWrite.Undoable);

    protected internal override IO<NamedWrite> Delete(RhinoDoc doc, NamedEntry entry)
        => Index(doc, entry.Name).Bind(index => Products.Accepted(() => doc.Markups.Delete(index, quiet: true))).Map(static _ => NamedWrite.Undoable);

    protected internal override IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport) => Hold(doc);

    public override Option<Func<RhinoDoc, NamedEntry, IO<Seq<Guid>>>> Members
        => Some<Func<RhinoDoc, NamedEntry, IO<Seq<Guid>>>>(static (doc, entry) => Index(doc, entry.Name).Map(index => Conversions.Rows(doc.Markups.GetObjectIds(index))));

    public override Option<Func<RhinoDoc, Guid, IO<Option<NamedEntry>>>> Current
        => Some<Func<RhinoDoc, Guid, IO<Option<NamedEntry>>>>(static (doc, viewport) => IO.lift(() =>
            Optional(doc.Views.ActiveView).Filter(view => view.ActiveViewportID == viewport)
                .Bind(_ => Conversions.Present(doc.Markups.ActiveIndex))
                .Bind(index => Optional(doc.Markups.FindIndex(index)))
                .Map(Entry)));

    private static NamedEntry Entry(Markup row)
        => new(Table, row.Name, Conversions.Present(row.Id));

    // --- [HOLDS]

    internal static IO<NamedWrite> Hold(RhinoDoc doc)
        => from view in Products.Of(() => doc.Views.ActiveView)
           from held in IO.lift(() => new ViewInfo(view.ActiveViewport))
           select new NamedWrite(
               Commits.WithinRedraw(doc, new RedrawPolicy.View(view), Ended(doc) >> Products.Accepted(() => view.ActiveViewport.PushViewInfo(held, includeTraceImage: true))),
               IO.lift(held.Dispose));

    // --- [HOSTS]

    internal static IO<int> Index(RhinoDoc doc, string name)
        => Table.Found(name, () => Conversions.Present(doc.Markups.Find(name)));

    internal static IO<Markup> Named(RhinoDoc doc, int index, StateName name)
        => MarkupRows.Table.Edit(doc, index, [Step.Set<Markup, string>(static row => row.Name, static (row, held) => row.Name = held, name)]);

    internal static IO<Unit> Ended(RhinoDoc doc)
        => IO.lift(() => doc.MarkupMode is not MarkupMode.None).Bind(active => when(active, Products.Accepted(() => doc.Markups.Cancel())).As());
}
