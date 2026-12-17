using Arches.Commands;
using Arches.Masonry;
using Arches.Profiles;
using Arches.Widgets;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rhino;
using Rhino.PlugIns;

namespace Arches;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal abstract class ArchesPlugIn : IDefined<PlugInDefinition> {

    // --- [WIDGET]

    private static readonly Atom<Seq<ObjectLook>> s_looks = Atom(Seq<ObjectLook>());

    private static IO<Unit> HideSelected(RhinoDoc doc, Option<ArchState> draft) {
        IO<Seq<ObjectLook>> hidden = new ObjectTarget.Selected(GripTargets.Owners).In(doc)
            .Map(static found => found.Filter(static owner => Arch.Definition.State(owner).IsSucc).Map(static owner => owner.Id).Strict())
            .Map(static ids => ids.IsEmpty ? Seq<ObjectLook>() : [new ObjectLook(new ObjectScope {
                Objects = ids, Selection = SelectionScope.Selected,
            }, [new LookEffect.Hidden()])]);
        return s_looks.ValueIO.Bind(shown => (draft.IsSome, shown.IsEmpty) switch {
            (true, true) => hidden.Bind(static looks => s_looks.SwapIO(_ => looks)).Map(unit),
            (false, false) => s_looks.SwapIO(static _ => []).Map(unit),
            _ => unitIO,
        });
    }

    // --- [TOOLBAR]

    internal static IconResource Icon(string name) => new IconResource.Embedded(typeof(ArchesPlugIn).Assembly, $"{name}.svg");

    private static Seq<CommandItem<Macro>> Items(ArchFamily family)
        => (PropertyItems.Of(ArchPlacement.Definitions[family], ArchPlacement.Type) with {
            Arrangement = ItemArrangement.FlyoutUnderCommand,
            Stops = family.Types,
            Alternate = [ArchPlacement.BothSides.To(value: true)],
            AlternateHelp = static (shown, effects) => string.Join(", ", shown.Caption.Cons(effects)),
            Presented = static type => new(type.Key) { Caption = type.Title, Help = type.Help, Icon = Icon(type.Key) },
            Whole = ArchPlacement.Definitions[family].Presentation,
        }).Groups.Flatten();

    // --- [PLUG_IN]

    private static readonly Presentation s_title = new(nameof(Arches));

    private static readonly Seq<CommandDefinition> s_actions = [ArchEditing.Edit, WallOpening.Definition, ArchEditing.Stones];

    public static PlugInDefinition Definition { get; } = new() {
        LoadTime = PlugInLoadTime.AtStartup,
        Commands = toSeq(ArchFamily.Items).Map(static family => ArchPlacement.Definitions[family]) + s_actions,
        Load = [
            ArchParts.Definition.Show(new WidgetSource<ArchState>.Following(
                static owner => Arch.Definition.State(owner).IsSucc,
                static (doc, id) => new WidgetSource<ArchState>.State(ArchState.Selected(doc, Some(id)), new WidgetHost.Overlay { Document = Some(doc), Owner = Some(id) }) {
                    Presence = IO.pure(WidgetPresence.Shown with { Waits = true }),
                    InspectionKey = Some(Eto.Forms.Keys.D),
                    Drafted = Some<Func<Option<ArchState>, IO<Unit>>>(held => HideSelected(doc, held)),
                })).Map(unit),
            new Rasm.RhinoCommon.Display.Conduits.Conduit { Looks = Some(s_looks) }.Enable(new Redraw.AllViews(Deferred: true)),
        ],
        Toolbars = new RuiFile {
            Containers = [new ToolbarContainer(s_title, IterableNE.create(new ToolbarTab(new ToolbarDefinition(s_title, [
                .. ArchFamily.Items.GroupBy(static family => family.Group).OrderBy(static group => group.Key).Select(static group => toSeq(group).Bind(Items).Strict()),
                s_actions.Map<CommandItem<Macro>>(static action => action.Item),
            ]))))],
        },
    };
}
