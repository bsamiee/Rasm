using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ContentStamp(Guid Id, Guid Type, uint Hash, string Name, string Notes, string Tags, bool Hidden) {
    internal static ContentStamp Of(RenderContent content)
        => new(content.Id, content.TypeId, content.RenderHash, content.Name, content.Notes, content.Tags, content.Hidden || content.IsHiddenByAutoDelete);
}

public sealed record ContentRows<TRow> where TRow : notnull {
    internal ContentRows(Seq<(ContentStamp Stamp, TRow Row)> held) => (Held, Rows) = (held, held.Map(static entry => entry.Row).Strict());

    internal Seq<(ContentStamp Stamp, TRow Row)> Held { get; }

    public Seq<TRow> Rows { get; }

    public Option<TRow> Find(Guid id) => Held.Find(entry => entry.Stamp.Id == id).Map(static entry => entry.Row);

    public bool Equals(ContentRows<TRow>? other) => other is not null && Rows == other.Rows;

    public override int GetHashCode() => Rows.GetHashCode();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ContentRows {
    public static ReadModel<ContentRows<TRow>> Of<T, TRow>(Func<T, TRow> read) where T : RenderContent where TRow : notnull {
        return new(HostEvent.Empty<uint>(), doc => IO.lift(() => Swept(doc, new ContentRows<TRow>([]))).OnMainThread) {
            Updates = doc => Contents.Changes.In(doc).Choose(change => Conversions.Present(Contents.Lists<T>(change.Kind), change.Content))
                .Choose(named => Some((ContentRows<TRow> rows) => IO.lift(() => named.Match(Some: id => Reread(doc, rows, id), None: () => Swept(doc, rows))))),
        };

        ContentRows<TRow> Reread(RhinoDoc doc, ContentRows<TRow> rows, Guid id) {
            Seq<(ContentStamp Stamp, TRow Row)> live = Contents.Live<T>(doc, id).Map(content => (ContentStamp.Of(content), read(content))).ToSeq();
            return new(rows.Find(id).IsSome ? rows.Held.Bind(entry => entry.Stamp.Id == id ? live : Seq(entry)).Strict() : rows.Held + live);
        }

        ContentRows<TRow> Swept(RhinoDoc doc, ContentRows<TRow> rows) {
            Seq<(ContentStamp Stamp, T Content)> live = Contents.Listed<T>(doc).Map(static content => (ContentStamp.Of(content), content)).Strict();
            FrozenDictionary<Guid, (ContentStamp Stamp, T Content)> found = live.ToFrozenDictionary(static entry => entry.Stamp.Id);
            FrozenSet<Guid> known = rows.Held.Map(static entry => entry.Stamp.Id).ToFrozenSet();
            return new((rows.Held.Choose(entry => found.TryGetValue(entry.Stamp.Id, out (ContentStamp Stamp, T Content) now)
                    ? Some(now.Stamp == entry.Stamp ? entry : (now.Stamp, Row: read(now.Content))) : None)
                + live.Filter(entry => !known.Contains(entry.Stamp.Id)).Map(entry => (entry.Stamp, Row: read(entry.Content)))).Strict());
        }
    }
}
