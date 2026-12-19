using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rhino.Commands;
using Rhino.Render;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.Render.Views;

// --- [MODELS] --------------------------------------------------------------------------

public enum EngineScope { Own, Every }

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
            Calls.Each(rows.Map((row, order) => Icons.DrawingIcon(row.Icon, IconSlot.Small).Bind(icon => IO.lift(() =>
                RenderContentMenu.AddMenuItem(
                    product,
                    LocalText.Of(row.Caption).Local,
                    order,
                    row.Separator,
                    row.TopLevel,
                    icon,
                    collection => Session.Run(IO.lift(() => Conversions.Rows(collection)).Bind(row.Run).ToResult()).IfFail(Result.Failure),
                    (collection, context) => Session.Run(IO.lift(() => row.Enabled(collection, context))).IfFail(alternative: false))))))
                .Map(static _ => unit)).OnMainThread;

    private bool Enabled(RenderContentCollection? collection, RenderContentMenu.Context context)
        => (Contexts.IsEmpty || Contexts.Exists(held => held == context)) && Scope.Covers(Conversions.Rows(collection));
}
