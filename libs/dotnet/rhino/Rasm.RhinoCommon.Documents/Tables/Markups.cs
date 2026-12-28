using System.ComponentModel;
using System.Drawing;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MarkupRevision(
    string CreatedBy, string ModifiedBy, int Revision, Option<NodaTime.LocalDateTime> Created, Option<NodaTime.LocalDateTime> Modified);

public sealed record MarkupEraser(int Index, Transform Transform);

public sealed class Markups : Table<Markup> {
    private Markups() { }

    public static Markups Table { get; } = new();

    // --- [ROWS]

    protected override RhinoDocCommonTable<Markup> Host(RhinoDoc doc) => doc.Markups;

    protected override Markup Fresh() => new();

    protected override Markup Copy(Markup live) => new(live);

    protected override string FreeName(RhinoDoc doc) => doc.Markups.GetUnusedMarkupName();

    protected override int Insert(RhinoDoc doc, Markup row) => doc.Markups.Add(row);

    protected override Option<Func<RhinoDoc, Markup, int>> Reference => Some<Func<RhinoDoc, Markup, int>>(static (doc, row) => doc.Markups.AddReferenceMarkup(row));

    protected override bool Write(RhinoDoc doc, Markup row, int index) => doc.Markups.Modify(row, index, quiet: true);

    // --- [SESSION]

    public static IO<Option<int>> ActiveIndex(RhinoDoc doc) => IO.lift(() => Conversions.Present(doc.Markups.ActiveIndex)).OnMainThread;

    public static IO<Seq<Guid>> ObjectIds(RhinoDoc doc, ComponentRef<Markup> address)
        => Table.Find(doc, address).Map(markup => toSeq(doc.Markups.GetObjectIds(markup.Index))).OnMainThread;

    public static IO<Seq<Guid>> ActiveObjectIds(RhinoDoc doc) => IO.lift(() => toSeq(doc.Markups.GetActiveObjectIds())).OnMainThread;

    public static IO<Markup> Duplicate(RhinoDoc doc, ComponentRef<Markup> address)
        => Commits.Write(doc,
            from source in Table.Find(doc, address)
            from added in Table.Inserted(doc, IO.lift(() => Conversions.Present(doc.Markups.Duplicate(source.Index)).ToFin(Fault.Of(RhinoReason.Declined, source.Id))))
            select added);

    public static IO<Markup> Create(RhinoDoc doc, RhinoView view, Seq<GeometryPair> members)
        => Commits.Write(doc, GeometryPair.WithAttributes(doc.CreateDefaultAttributes, members, (geometries, attributes) =>
            Table.Inserted(doc, IO.lift(() =>
                Conversions.Present(doc.Markups.Create(view, geometries, attributes)).ToFin(Fault.Of(RhinoReason.Declined, view.MainViewport.Id))))));

    [Description("Draws these members from this view in place of what the markup holds")]
    public static IO<Unit> Replace(RhinoDoc doc, ComponentRef<Markup> address, RhinoView view, Seq<GeometryPair> members)
        => Commits.Write(doc, Table.Find(doc, address).Bind(markup => (
            from shown in use(() => new ViewInfo(view.ActiveViewport))
            from held in Session(doc)
            from saved in (
                from ended in Ended(doc)
                from opened in Calls.Accepted(() => doc.Markups.Edit(markup.Index))
                from viewed in Calls.Accepted(() => (doc.Views.ActiveView ?? view).ActiveViewport.PushViewInfo(shown, includeTraceImage: true))
                from stale in ActiveObjectIds(doc)
                from cleared in ObjectEdits.Remove(doc, new ObjectTarget.Ids(stale), Prune.Delete)
                from drawn in ObjectEdits.Add(doc, members)
                from stored in Calls.Accepted(doc.Markups.Save)
                select stored).Ensuring(held.Revert).Ensuring(held.Release)
            select saved).Bracket()));

    public static IO<Unit> View(RhinoDoc doc, ComponentRef<Markup> address)
        => Commits.Write(doc, Table.Find(doc, address).Bind(markup => EditTransaction.Held(Session(doc), Ended(doc) >> Calls.Accepted(() => doc.Markups.View(markup.Index)))));

    [Description("Brings back the open markup and the view of the active viewport")]
    public static IO<DocumentHold> Session(RhinoDoc doc)
        => IO.lift(() => (
                Mode: doc.MarkupMode,
                Active: Conversions.Present(doc.Markups.ActiveIndex).Bind(index => Optional(doc.Markups.FindIndex(index))).Map(static row => row.Id),
                View: Optional(doc.Views.ActiveView).Map(static view => (Target: view, Info: new ViewInfo(view.ActiveViewport)))))
            .Map(prior => new DocumentHold(
                when(IO.lift(() => doc.IsLive),
                    from ended in Ended(doc)
                    from shown in prior.View.Traverse(held => Commits.Drawn(doc, new Redraw.View(held.Target), Calls.Accepted(() => held.Target.ActiveViewport.PushViewInfo(held.Info, includeTraceImage: true)))).As()
                    from standing in IO.lift(() => prior.Active.Bind(id => Conversions.Present(doc.Markups.Find(id, ignoreDeletedMarkups: true))))
                    from opened in standing.Traverse(index => Calls.Accepted(() => prior.Mode switch {
                        MarkupMode.View => doc.Markups.View(index),
                        MarkupMode.Edit => doc.Markups.Edit(index),
                        MarkupMode.None or MarkupMode.Create => true,
                    })).As()
                    select unit).As(),
                IO.lift(() => prior.View.Iter(static held => held.Info.Dispose()))))
            .OnMainThread;

    private static IO<Unit> Ended(RhinoDoc doc) => when(IO.lift(() => doc.MarkupMode is not MarkupMode.None), Calls.Accepted(doc.Markups.Cancel)).As();

    public static IO<Unit> Edit(RhinoDoc doc, ComponentRef<Markup> address)
        => Table.Find(doc, address).Bind(markup => Calls.Accepted(() => doc.Markups.Edit(markup.Index))).OnMainThread;

    public static IO<Unit> Save(RhinoDoc doc) => Calls.Accepted(doc.Markups.Save).OnMainThread;

    public static IO<Unit> Cancel(RhinoDoc doc) => Calls.Accepted(doc.Markups.Cancel).OnMainThread;

    // --- [CONTENT]

    public static IO<Option<Bitmap>> BackgroundImage(Markup markup)
        => Scopes.Acquired(IO.lift(() => Optional(markup.GetBackgroundImage()))).OnMainThread;

    public static IO<Option<ReadOnlyMemory<byte>>> BackgroundImageBytes(Markup markup)
        => IO.lift(() => Optional(markup.GetBackgroundImageBytes()).Map(static bytes => new ReadOnlyMemory<byte>(bytes))).OnMainThread;

    public static IO<Option<Bitmap>> Bitmap(Markup markup)
        => Scopes.Acquired(IO.lift(() => Optional(markup.Bitmap))).OnMainThread;

    public static IO<Option<Bitmap>> Thumbnail(Markup markup, int height)
        => IO.lift(() => Fault.Unless(height > 0, RhinoReason.OutOfRange, height))
            .Bind(_ => Scopes.Acquired(IO.lift(() => Optional(markup.Thumbnail(height)))))
            .OnMainThread;

    public static IO<Option<ViewportInfo>> Viewport(Markup markup)
        => Scopes.Acquired(IO.lift(() => Optional(markup.Viewport))).OnMainThread;

    public static IO<Unit> WriteToFile(Markup markup) => IO.lift(markup.WriteToFile).OnMainThread;

    public static IO<Unit> CopyToClipboard(Markup markup) => IO.lift(markup.CopyToClipboard).OnMainThread;

    public static Option<NodaTime.LocalDateTime> Created(Markup markup) => Conversions.Present(markup.Created);

    public static Option<NodaTime.LocalDateTime> Modified(Markup markup) => Conversions.Present(markup.Modified);

    public static Option<MarkupRevision> RevisionHistory(Markup markup)
        => markup.ReadRevisionHistory(out string createdBy, out string modifiedBy, out int revision, out DateTime created, out DateTime modified)
            ? Some(new MarkupRevision(
                Conversions.Unset(Optional(createdBy)),
                Conversions.Unset(Optional(modifiedBy)),
                revision,
                Conversions.Present(created),
                Conversions.Present(modified)))
            : None;

    public static Seq<MarkupEraser> ErasersHiding(ObjectAttributes ink, Seq<ObjectAttributes> objects) {
        int count = Markup.GetErasersHiding(ink, [.. objects], out int[] indices, out Transform[] transforms);
        return count <= 0 || indices is null || transforms is null
            ? []
            : toSeq(Range(0, Math.Min(count, Math.Min(indices.Length, transforms.Length))))
                .Map(i => new MarkupEraser(indices[i], transforms[i])).Strict();
    }
}
