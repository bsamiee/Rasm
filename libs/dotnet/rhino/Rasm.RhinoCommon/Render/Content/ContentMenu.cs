using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;
using Rhino.Commands;
using Rhino.Render;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ContentScope(RenderContentKind Kinds) {
    public HashSet<Guid> Types { get; init; }

    public bool Covers(RenderContent content) => Contents.Covers(Kinds, content) && (Types.IsEmpty || Types.Contains(content.TypeId));

    internal bool Covers(Seq<RenderContent> selected) => !selected.IsEmpty && selected.ForAll(Covers);
}

public sealed record ContentMenuRow(string Caption, IconResource Icon, ContentScope Scope, Func<Seq<RenderContent>, IO<Unit>> Run) {
    public Seq<RenderContentMenu.Context> Contexts { get; init; }
    public RenderContentMenu.SeparatorStyle Separator { get; init; }
    public bool TopLevel { get; init; }

    public static IO<Unit> Register(Seq<ContentMenuRow> rows)
        => rows.IsEmpty ? unitIO : IO.lift(static () => Session.Product).Bind(product =>
            Calls.Each(rows.Map((row, order) => Icons.DrawingIcon(row.Icon, IconSlot.Small).Bind(icon => IO.lift(() => RenderContentMenu.AddMenuItem(
                product, LocalText.Of(row.Caption).Local, order, row.Separator, row.TopLevel, icon,
                collection => Session.Run(IO.lift(() => Conversions.Rows(collection)).Bind(row.Run).ToResult()).IfFail(Result.Failure),
                (collection, context) => (row.Contexts.IsEmpty || row.Contexts.Exists(held => held == context))
                    && Session.Run(IO.lift(() => row.Scope.Covers(Conversions.Rows(collection)))).IfFail(alternative: false))))))
                .Map(static _ => unit)).OnMainThread;
}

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
