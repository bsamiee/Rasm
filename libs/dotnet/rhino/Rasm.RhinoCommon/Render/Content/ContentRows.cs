using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ContentRows<TRow> where TRow : notnull {
    internal ContentRows(Seq<(Guid Id, TRow Row)> held) => (Held, Rows) = (held, held.Map(static entry => entry.Row).Strict());

    internal Seq<(Guid Id, TRow Row)> Held { get; }

    public Seq<TRow> Rows { get; }

    public Option<TRow> Find(Guid id) => Held.Find(entry => entry.Id == id).Map(static entry => entry.Row);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ContentRows {
    public static ReadModel<ContentRows<TRow>> Of<T, TRow>(Func<T, TRow> read) where T : RenderContent where TRow : notnull {
        return new(HostEvent.Empty<uint>(), Listed) {
            Updates = doc => Contents.Changes.In(doc).Choose(change => Conversions.Present(Contents.Lists<T>(change.Kind), change.Content))
                .Choose(named => Some((ContentRows<TRow> rows) => named.Match(Some: id => IO.lift(() => Reread(doc, rows, id)), None: () => Listed(doc)))),
        };

        IO<ContentRows<TRow>> Listed(RhinoDoc doc) => Contents.Rows<T>(doc).Map(contents => new ContentRows<TRow>(contents.Map(content => (content.Id, Row: read(content))).Strict()));

        ContentRows<TRow> Reread(RhinoDoc doc, ContentRows<TRow> rows, Guid id) {
            Seq<(Guid Id, TRow Row)> live = Contents.Live<T>(doc, id).Map(content => (Id: id, Row: read(content))).ToSeq();
            return new(rows.Find(id).IsSome ? rows.Held.Bind(entry => entry.Id == id ? live : Seq(entry)).Strict() : rows.Held + live);
        }
    }
}
