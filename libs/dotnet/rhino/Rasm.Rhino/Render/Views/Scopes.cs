using Rasm.Rhino.Commands;
using Rasm.Rhino.Render.Content;
using Rasm.Rhino.UI.Styling;
using Rhino.Commands;
using Rhino.Render;
using Rhino.UI.Controls;

namespace Rasm.Rhino.Render.Views;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class EngineScope {
    public static readonly EngineScope Own = new(alwaysShow: false, static () => Session.PlugIn.Id);
    public static readonly EngineScope Every = new(alwaysShow: true, static () => new Guid(0x99999999, 0x9999, 0x9999, 0x99, 0x99, 0x99, 0x99, 0x99, 0x99, 0x99, 0x99));

    public bool AlwaysShow { get; }

    [UseDelegateFromConstructor]
    public partial Guid TabEngineId();
}

public sealed record ContentScope(RenderContentKind Kinds) {
    public HashSet<Guid> Types { get; init; }

    public bool Covers(RenderContent content) => Kinds.HasFlag(Contents.KindOf(content)) && (Types.IsEmpty || Types.Contains(content.TypeId));
}

public sealed record ContentMenuRow(string Caption, IconResource Icon, ContentScope Scope, Func<Seq<RenderContent>, IO<Unit>> Run) {
    public HashSet<RenderContentMenu.Context> Contexts { get; init; }
    public RenderContentMenu.SeparatorStyle Separator { get; init; }
    public bool TopLevel { get; init; }

    public static IO<Unit> Register(Seq<ContentMenuRow> rows) =>
        Products.Each(rows.Map(static (row, order) =>
                from icon in Icons.DrawingIcon(row.Icon, IconSlot.Small)
                from added in IO.lift(() => RenderContentMenu.AddMenuItem(
                    Session.PlugIn.Id,
                    LocalText.Of(row.Caption).Local,
                    order,
                    row.Separator,
                    row.TopLevel,
                    icon,
                    collection => Session.Run(Results.Of(IO.lift(() => Conversions.Rows(collection)).Bind(row.Run)), Result.Failure),
                    (collection, context) => Session.Run(IO.lift(() => row.Enabled(Conversions.Rows(collection), context)), failed: false)))
                select added))
            .Map(unit);

    private bool Enabled(Seq<RenderContent> selected, RenderContentMenu.Context context) =>
        (Contexts.IsEmpty || Contexts.Contains(context)) && !selected.IsEmpty && selected.ForAll(Scope.Covers);
}
