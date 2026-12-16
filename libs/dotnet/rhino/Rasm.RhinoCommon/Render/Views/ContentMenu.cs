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

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class EngineScope {
    public static readonly EngineScope Own = new(alwaysShow: false, static () => Session.PlugIn.Map(static plugIn => plugIn.Id).IfFail(Guid.Empty));
    public static readonly EngineScope Every = new(alwaysShow: true, static () => new Guid(0x99999999, 0x9999, 0x9999, 0x99, 0x99, 0x99, 0x99, 0x99, 0x99, 0x99, 0x99));

    public bool AlwaysShow { get; }

    [UseDelegateFromConstructor]
    public partial Guid TabEngineId();
}

public sealed record ContentScope(RenderContentKind Kinds) {
    public HashSet<Guid> Types { get; init; }

    public bool Covers(RenderContent content) => Contents.Covers(Kinds, content) && (Types.IsEmpty || Types.Contains(content.TypeId));
}

public sealed record ContentMenuRow(string Caption, IconResource Icon, ContentScope Scope, Func<Seq<RenderContent>, IO<Unit>> Run) {
    public Seq<RenderContentMenu.Context> Contexts { get; init; }
    public RenderContentMenu.SeparatorStyle Separator { get; init; }
    public bool TopLevel { get; init; }

    public static IO<Unit> Register(Seq<ContentMenuRow> rows)
        => Products.Each(rows.Map(static (row, order) => Icons.DrawingIcon(row.Icon, IconSlot.Small).Bind(icon => IO.lift(() => Session.PlugIn).Bind(plugIn => IO.lift(() =>
                RenderContentMenu.AddMenuItem(
                    plugIn.Id,
                    LocalText.Of(row.Caption).Local,
                    order,
                    row.Separator,
                    row.TopLevel,
                    icon,
                    collection => Session.Run(IO.lift(() => Conversions.Rows(collection)).Bind(row.Run).ToResult()).IfFail(Result.Failure),
                    (collection, context) => Session.Run(IO.lift(() => row.Enabled(collection, context))).IfFail(alternative: false)))))))
            .Map(static _ => unit);

    private bool Enabled(RenderContentCollection? collection, RenderContentMenu.Context context)
        => (Contexts.IsEmpty || Contexts.Exists(held => held == context)) && Conversions.Rows(collection) is { IsEmpty: false } selected && selected.ForAll(Scope.Covers);
}
