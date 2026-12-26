using System.Runtime.InteropServices;
using MaterialStudio.Interface;
using MaterialStudio.Viewport;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Mounting;
using Rhino;
using Rhino.PlugIns;

namespace MaterialStudio;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal abstract class MaterialStudioPlugIn : IDefined<PlugInDefinition> {
    public static PlugInDefinition Definition { get; } = new() {
        LoadTime = PlugInLoadTime.AtStartup,
        Views = [MaterialsPanel.Definition],
        Registered = [MetalMaterial.Registered(TimeProvider.System)],
        Commands = [MaterialsPanel.Open],
    };
}

[Guid("1d198876-8f59-4244-8826-48cca927f102")]
public sealed class MaterialsPanel(RhinoDoc document) : DefinedPanel<MaterialsPanel>(document), IDefined<HostView.Panel> {
    private static RhinoInterface<MaterialCatalog> Interface { get; } = new(typeof(MaterialsPanel), MaterialEditor.Definition, MaterialCatalog.Source) {
        Clock = TimeProvider.System,
        Placement = new DockPlacement.Beside(Rhino.UI.PanelIds.Materials),
        Model = Placement.Model,
        Drafted = Some<Func<RhinoDoc, Option<(Option<HashSet<Key>> Selection, MaterialCatalog Value)>, IO<Unit>>>(MaterialCatalog.Drafted),
        Observe = MaterialCatalog.Observe,
    };

    public static HostView.Panel Definition { get; } = Interface.Panel with {
        Presentation = Interface.Panel.Presentation with { Name = nameof(MaterialStudio), Caption = "Material Studio" },
    };

    internal static CommandDefinition Open { get; } = new(nameof(MaterialStudio), new CommandInput.Document(static run => MaterialCatalog.Show(run.Document)));

    internal static IO<Unit> Edit(RhinoDoc doc) => Page(doc, MaterialEditor.Edit.Key);

    internal static IO<Unit> Model(RhinoDoc doc) => Page(doc, MaterialEditor.Model.Key);

    internal static IO<Unit> Ask<T>(RhinoDoc doc, Question<T> question, Func<T, IO<Unit>> accepted) where T : notnull
        => IO.lift(() => ignore(Session.StartAsync(Interface.Show(doc).Bind(shown => shown.Session.Ask(question).OnMainThread)
            .Bind(answer => answer.Match(Some: accepted, None: static () => unitIO)).Bracket(), question.Title)));

    private static IO<Unit> Page(RhinoDoc doc, Key tool)
        => Interface.Show(doc, expand: true).Bind(shown => shown.Session.Show(state => {
            SessionLayout layout = state.Layout with { Tool = tool };
            return state with { Hidden = false, Focused = None, Layout = layout with { Queries = layout.Queries.Remove(layout.Query) } };
        }));
}
