using System.Runtime.InteropServices;
using MaterialStudio.Delivery;
using MaterialStudio.Editing;
using MaterialStudio.Library;
using MaterialStudio.Repairs;
using MaterialStudio.Surfaces;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.Commands;

namespace MaterialStudio;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class StudioTools {
    internal static Key Find { get; } = new Key.Named(nameof(Find));
    internal static Key Edit { get; } = new Key.Named(nameof(Edit));
    internal static Key Graph { get; } = new Key.Named(nameof(Graph));
    internal static Key Paint { get; } = new Key.Named(nameof(Paint));
    internal static Key Compare { get; } = new Key.Named(nameof(Compare));
    internal static Key Place { get; } = new Key.Named(nameof(Place));

    extension(Option<SessionView> session) {
        internal bool Shows(Key tool) => session.Exists(held => !held.Hidden && held.Panel != PanelState.Closed && held.Tool == tool);
    }

    internal static StateScope<StudioState, MaterialFinish> Finished { get; } = new(static state => state.Finish) {
        Write = Some<Func<StudioState, MaterialFinish, Fin<StudioState>>>(static (state, finish) => state.With(finish)),
    };

    internal static Row<StudioState> Note(string name, Func<StudioState, Option<string>> text)
        => Row.Show<StudioState>(name, state => new View.Text(text(state).IfNone("")) { Role = TypeRole.Note }) with { Shown = state => text(state).IsSome };

    private static readonly Group<StudioState> s_material = new(
        Row.Of<StudioState, string>("Name", static state => Some(state.Title), static (state, name) => state with { Edited = state.Edited with { Name = Conversions.Present(name.Trim()) } }),
        Row.Run<StudioState>("Refresh Images", static state => state.Refresh) with {
            Shown = static state => state.Finish.Exists(static finish => !finish.Design.Images.IsEmpty),
        },
        Row.Run<StudioState>("Show in Rhino Materials", static state => Contents.ShowMaterials(state.Document, state.Stored.Map(static entry => entry.Id).ToSeq())) with {
            Shown = static state => state.Stored.IsSome,
        },
        FormedView.Show,
        Row.Run<StudioState>("Make an Editable Copy", static state => state.Stored.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialEntry)))
            .Map(entry => entry.Content(state.Document).Bind(content => StudioState.Copied(state.Document, content)))) with {
            Shown = static state => state.Stored.Exists(static entry => !entry.Editable),
            Help = "Rhino edits this kind of material itself. The copy is Physically Based and opens here.",
        });

    internal static Seq<Tool<StudioState>> All { get; } = [
        new Tool<StudioState>(nameof(Find), MaterialGallery.Groups) {
            Help = "Name, trade word or control", Actions = MaterialFiles.Sources, Focus = Some(new Key.Named(nameof(Search)).Under(Find)),
        },
        new Tool<StudioState>(nameof(Edit), [s_material, StateEditor.Library, StateEditor.States, .. PhysicalEditor.Groups, MixEditor.Mix, Laying.Again, DrawingEditor.Drawing, BondEditor.Bond, JointEditor.Joints, HistoryEditor.Age, Building.Guide, ControlEditor.Controls]) {
            Help = "Find a control", Shown = static state => state.Appearance.IsSome,
        },
        new Tool<StudioState>(nameof(Graph), DesignGraph.Rows) {
            Help = "Find a stage or a control", Actions = DesignGraph.Actions, Shown = static state => state.Finish.IsSome,
            Drawn = Some<Func<Form<StudioState>, View>>(DesignGraph.Drawn),
            Width = new Sizing.Share(Fraction.Create(0.6f)) { Min = new StyleLength(300f), Max = new StyleLength(640f) },
        },
        new Tool<StudioState>(nameof(Paint), RepairBrush.Groups) { Shown = static state => state.Stored.IsSome && state.Finish.IsSome },
        new Tool<StudioState>(nameof(Compare), Comparison.Groups) { Shown = static state => state.Appearance.IsSome },
        new Tool<StudioState>(nameof(Place), Placement.Groups) { Shown = static state => state.Appearance.IsSome || !state.Stretched.IsEmpty },
        new Tool<StudioState>("Send", MaterialFiles.Groups.Add(BrickSolids.Rows)),
    ];
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[Guid("1d198876-8f59-4244-8826-48cca927f102")]
internal static class StudioPanel {
    private static readonly Seq<Seq<PanelPart>> s_sheet = [[PanelPart.Search, PanelPart.Dock], [PanelPart.Content], [PanelPart.Divider], [PanelPart.Actions]];

    internal static PanelDefinition<StudioState> Interface { get; } = new(new Interface<StudioState>(StudioTools.All.Map(static tool => tool with { Search = new() { Prompt = tool.Help || Some(tool.Name) } })) {
        Docked = new(new Place.Panel()) { Lines = [[PanelPart.Switcher], .. s_sheet], Gap = Gap.Inset },
        Undocked = new(new Place.Floating(UnitPoint.Trailing, UnitPoint.Leading, UnitPoint.TopTrailing, UnitPoint.Start) { Region = Region.Active, Movable = true }) {
            Lines = s_sheet,
            Gap = Gap.Inset,
            Width = new Sizing.Share(Fraction.Create(0.45f)) { Min = new StyleLength(240f), Max = new StyleLength(300f) },
            MaxHeight = Fraction.Create(2f / 3f),
        },
        Collapsed = None,
        WhileHeld = Some(Fraction.MinValue),
        Panes = [MaterialBar.Overlay],
        Commands = [MaterialBar.Apply, MaterialBar.ApplyTo, MaterialBar.Material, MaterialBar.Original, Comparison.Flick],
        Hide = Some<Shortcut>(new Shortcut.Pressed('/')),
        Search = Some<Shortcut>(new Shortcut.Pressed('f')),
        SearchArrangement = Some<Arrangement>(MaterialGallery.Tiles),
        Dropped = Some(MaterialGallery.Dropped),
        Cancel = static (state, session, _) => (session.Hidden, session.Panel == PanelState.Undocked, state.Bench.Compared.IsSome || state.Bench.Tried.IsSome || state.Bench.SettingOut.IsSome) switch {
            (false, _, _) when state.Bench.Laying.Picks => Some(state.Bring(static bench => bench with { Laying = bench.Laying.Rested() })),
            (false, true, _) => Some(Close(state.Document)),
            (false, false, true) => Some(state.Bring(static bench => bench.With(bench.Subject) with { SettingOut = None })),
            _ => None,
        },
        Theme = StudioTheme.Themed,
    }, StudioState.Source) {
        Identity = typeof(StudioPanel),
        Presentation = new(nameof(MaterialStudio)) { Caption = "Material Studio" },
        Clock = TimeProvider.System,
        Placement = new DockPlacement.Beside(Rhino.UI.PanelIds.Materials),
        Model = static state => Placement.Model(state) + MixEditor.Model(state) + BondEditor.Model(state) + Laying.Model(state) + RepairBrush.Model(state) + ControlEditor.Model(state) + Building.Model(state) + Reach.Outlined(state),
        InViewport = Some(Comparison.Divider),
        Subjects = static state => state.Selected.Map(static row => row.Bounds),
        Drafted = StudioState.Drafted,
        Observe = StudioState.Observe,
    };

    internal static HostView.Panel Definition { get; } = Interface.Panel;

    internal static CommandDefinition Command { get; } = new(nameof(MaterialStudio), static run => run.Mode switch {
        RunMode.Interactive => Toggle(run.Document),
        RunMode.Scripted => Prompt.Choose("Tool to open", Toggle(run.Document)).Offering(Options).Ask(run.Document),
    }) { Presentation = Definition.Presentation };

    private static Seq<(string Name, Func<RhinoDoc, IO<Unit>> Chosen)> Options
        => StudioTools.All.Map(static tool => (tool.Name, Chosen: (Func<RhinoDoc, IO<Unit>>)(doc => Open(doc, tool.Key))))
            .Add(("Apply", static doc => StudioState.Read(doc).Bind(static state => IO.lift(state.Applied)).Bind(identity)));

    // --- [TOOLS]

    internal static IO<Unit> Open(RhinoDoc doc, Key tool, Option<string> sought = default)
        => from docked in Definition.Host.Visible(doc, isSelectedTab: false)
           from opened in Arranged(doc, layout => layout with {
               Tool = tool,
               Panel = docked ? PanelState.Docked : PanelState.Undocked,
               Queries = sought.Fold(layout.Queries, (queries, words) => queries.AddOrUpdate((layout with { Tool = tool }).Query, words)),
           })
           select opened;

    internal static IO<Unit> Close(RhinoDoc doc)
        => StudioState.Bring(doc, static bench => bench with { Tried = None, Hovered = None }) >> Arranged(doc, static layout => layout with { Panel = PanelState.Closed });

    private static IO<Unit> Toggle(RhinoDoc doc)
        => from visible in StudioState.Visible(doc)
           from shown in Interface.Show(doc)
           from changed in shown.Session.Show(state => state with { Hidden = visible })
           select unit;

    private static IO<Unit> Arranged(RhinoDoc doc, Func<SessionLayout, SessionLayout> change)
        => from shown in Interface.Show(doc)
           from revealed in shown.Session.Show(static state => state with { Hidden = false })
           from arranged in shown.Arrange(change)
           select arranged;
}
