using System.Runtime.InteropServices;
using MaterialStudio.Delivery;
using MaterialStudio.Editing;
using MaterialStudio.Interface;
using MaterialStudio.Library;
using MaterialStudio.Surfaces;
using Rasm.Metal.Materials;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Mounting;
using Rhino;
using Rhino.Commands;

namespace MaterialStudio;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class StudioTools {
    internal static Key Edit { get; } = new Key.Named(nameof(Edit));
    internal static Key Place { get; } = new Key.Named(nameof(Place));

    internal static StateScope<StudioState, MaterialFinish> Finished { get; } = new(static state => state.Finish) {
        Write = Some<Func<StudioState, MaterialFinish, Fin<StudioState>>>(static (state, finish) => state.With(finish)),
    };

    internal static StateScope<MaterialFinish, MaterialDesign> Finish { get; } = new(static finish => Some(finish.Design)) {
        Write = Some<Func<MaterialFinish, MaterialDesign, Fin<MaterialFinish>>>(static (finish, design) => finish with { Design = design }),
    };

    private static readonly Group<StudioState> s_material = new(
        Row.Of<StudioState, string>("Name", static state => Some(state.Title), static (state, name) => state with { Name = Conversions.Present(name.Trim()) }),
        Row.Run<StudioState>("Refresh Images", static state => state.Refresh) with {
            Shown = static state => state.Finish.Exists(static finish => !finish.Design.Images.IsEmpty),
        },
        Row.Run<StudioState>("Show in Rhino Materials", static state => Contents.ShowMaterials(state.Document, state.Stored.Map(static entry => entry.Id).ToSeq())) with {
            Shown = static state => state.Stored.IsSome,
        },
        Row.Run<StudioState>("Make an Editable Copy", static state => state.Stored.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialEntry)))
            .Map(entry => entry.Content(state.Document).Bind(content => StudioState.Copied(state.Document, content)))) with {
            Shown = static state => state.Stored.Exists(static entry => !entry.Editable),
            Help = "Rhino edits this kind of material itself. The copy is Physically Based and opens here.",
        });

    internal static Seq<Tool<StudioState>> All { get; } = [
        new Tool<StudioState>("Find", MaterialGallery.Groups) { Help = "Name, trade word or control", Actions = MaterialFiles.Sources },
        new Tool<StudioState>(nameof(Edit), [s_material, .. PhysicalEditor.Groups, MaterialForm.Steps.Under(Finish).Under(Finished)]) {
            Key = Edit, Help = "Find a control", Shown = static state => state.Appearance.IsSome,
        },
        new Tool<StudioState>("Compare", Comparison.Groups) { Shown = static state => state.Appearance.IsSome },
        new Tool<StudioState>(nameof(Place), Placement.Groups) { Key = Place, Shown = static state => state.Appearance.IsSome },
        new Tool<StudioState>("Send", MaterialFiles.Groups),
    ];
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[Guid("1d198876-8f59-4244-8826-48cca927f102")]
public sealed class StudioPanel(RhinoDoc document) : DefinedPanel<StudioPanel>(document), IDefined<HostView.Panel> {
    internal static PanelDefinition<StudioState> Interface { get; } = new(typeof(StudioPanel), new Interface<StudioState>(StudioTools.All) {
        Switcher = new Arrangement.Tabs(),
        Collapses = false,
        WhileHeld = Some(Fraction.MinValue),
        Panel = Some(ToolSheet.Drawn),
        Panes = [MaterialBar.Pane],
        Commands = [MaterialBar.Original, Comparison.Flick],
        Hide = Some<Shortcut>(new Shortcut.Pressed('/')),
        Search = Some<Shortcut>(new Shortcut.Pressed('f')),
        SearchArrangement = Some<Arrangement>(MaterialGallery.Tiles),
        Dropped = Some(MaterialFiles.Dropped),
        Cancel = static (state, session, _) => (session.Hidden, session.Panel == PanelState.Undocked, state.Bench.Rival.IsSome) switch {
            (false, true, _) => Some(Closed(state.Document)),
            (false, false, true) => Some(state.Bring(static bench => bench with { Rival = None, ShowsRival = false })),
            _ => None,
        },
        Theme = Appearance.Themed,
    }, StudioState.Source) {
        Presentation = new(nameof(MaterialStudio)) { Caption = "Material Studio" },
        Clock = TimeProvider.System,
        Placement = new DockPlacement.Beside(Rhino.UI.PanelIds.Materials),
        Model = Placement.Model,
        Drafted = Some(StudioState.Drafted),
        Observe = StudioState.Observe,
    };

    public static HostView.Panel Definition { get; } = Interface.Panel;

    internal static CommandDefinition Command { get; } = Interface.Open with {
        Input = new CommandInput.Document(static run => run.Mode switch {
            RunMode.Interactive => Toggle(run.Document),
            RunMode.Scripted => (Prompt.Of("Tool to open", new ValueRequest<Unit>(new Domain<Unit>.Any()), static _ => IO.fail<Unit>(Errors.Cancelled)) with {
                Options = Some(PromptOptions.Choose(Options)),
                Accepts = new() { Nothing = Some(new NothingEntry<Unit>(None, Toggle(run.Document))) },
            }).Ask(run.Document),
        }),
    };

    private static Seq<(string Name, Func<RhinoDoc, IO<Unit>> Chosen)> Options
        => StudioTools.All.Map(static tool => (tool.Name, Chosen: (Func<RhinoDoc, IO<Unit>>)(doc => Open(doc, tool.Key))))
            .Add(("Apply", static doc => StudioState.Read(doc).Bind(static state => IO.lift(state.Applied)).Bind(identity)));

    // --- [TOOLS]

    internal static IO<Unit> Open(RhinoDoc doc, Key tool) => Changed(doc, layout => layout with {
        Tool = tool,
        Panel = layout.Panel == PanelState.Docked ? PanelState.Docked : PanelState.Undocked,
    });

    internal static IO<Unit> Toggle(RhinoDoc doc, Key tool)
        => Interface.Show(doc).Bind(static shown => shown.Session.Shown).Bind(state => state is { Hidden: false, Layout: var layout }
            && layout.Panel == PanelState.Undocked && layout.Tool == tool ? Closed(doc) : Open(doc, tool));

    private static IO<Unit> Toggle(RhinoDoc doc)
        => from visible in StudioState.Visible(doc)
           from shown in Interface.Show(doc)
           from changed in shown.Session.Show(state => state with { Hidden = visible })
           select unit;

    private static IO<Unit> Closed(RhinoDoc doc)
        => StudioState.Bring(doc, static bench => bench with { Tried = None }) >> Changed(doc, static layout => layout with { Panel = PanelState.Closed });

    private static IO<Unit> Changed(RhinoDoc doc, Func<SessionLayout, SessionLayout> change)
        => Interface.Show(doc).Bind(shown => shown.Session.Show(state => state with { Hidden = false, Focused = None, Layout = change(state.Layout) }));
}
