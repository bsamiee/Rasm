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

    private static IO<Unit> Hidden(RhinoDoc doc, bool held)
        => s_looks.ValueIO.Bind(shown => when(held == shown.IsEmpty, (held ? Selected(doc) : IO.pure(Seq<ObjectLook>())).Bind(static looks => s_looks.SwapIO(_ => looks)).Map(static _ => unit)).As());

    private static IO<Seq<ObjectLook>> Selected(RhinoDoc doc)
        => new ObjectTarget.Selected().In(doc).Map(static found => Seq(new ObjectLook(
            new ObjectScope { Objects = found.Filter(static owner => Arch.Definition.State(owner).IsSucc).Map(static owner => owner.Id).Strict() }, [new LookEffect.Hidden()])));

    private static readonly WidgetSource<ArchState> s_selected = new WidgetSource<ArchState>.Following(
        static owner => Arch.Definition.State(owner).IsSucc,
        static (doc, id) => new WidgetSource<ArchState>.State(ArchState.Selected(doc, Some(id)), new Residence.Overlay { Document = Some(doc), Owner = Some(id) }) {
            Presence = IO.pure(WidgetPresence.Shown with { Waits = true }),
            Drafted = Some<Func<Option<ArchState>, IO<Unit>>>(held => Hidden(doc, held.IsSome)),
        });

    // --- [TOOLBAR]

    private static Presentation Presented(string name, string caption, string help, string icon)
        => new(name) { Caption = caption, Help = help, Icon = new IconResource.Embedded(typeof(ArchesPlugIn).Assembly, $"{icon}.svg") };

    private static Seq<CommandItem<Macro>> Items(ArchFamily family)
        => (PropertyItems.Of(ArchPlacement.Definitions[family], ArchPlacement.Type) with {
            Arrangement = ItemArrangement.FlyoutUnderCommand,
            Stops = family.Types,
            Alternate = [ArchPlacement.BothSides.To(value: true)],
            AlternateHelp = static (shown, _) => $"{shown.Caption}, from the middle of its span",
            Presented = static type => Presented(type.Key, type.Title, type.Help, type.Key),
            Whole = Presented(family.Key, family.Title, $"{family.Title} Arch: {family.Forms}", family.Types[0].Key),
        }).Groups.Flatten();

    private static CommandItem<Macro> Button(CommandDefinition command, string name, string help)
        => new CommandItem<Macro>.Run(Presented(command.EnglishName, name, help, name), Macro.Of(command));

    // --- [PLUG_IN]

    public static PlugInDefinition Definition { get; } = new() {
        LoadTime = PlugInLoadTime.AtStartup,
        Commands = [.. toSeq(ArchFamily.Items).Map(static family => ArchPlacement.Definitions[family]), ArchEditing.Edit, WallOpening.Definition, ArchEditing.Stones],
        Load = [
            ArchParts.Definition.Show(s_selected).Map(static _ => unit),
            new Rasm.RhinoCommon.Display.Conduits.Conduit { Looks = Some(s_looks) }.Enable(new Redraw.AllViews(Deferred: true)),
        ],
        Toolbars = new RuiFile {
            Containers = [new ToolbarContainer(new Presentation(nameof(Arches)), IterableNE.create(new ToolbarTab(new ToolbarDefinition(new Presentation(nameof(Arches)), [
                .. toSeq(ArchFamily.Items.GroupBy(static family => family.Group)).Map(static group => toSeq(group).Bind(Items).Strict()),
                [
                    Button(ArchEditing.Edit, "Edit", "Edit arches by typing their values"),
                    Button(WallOpening.Definition, "Opening", "Cut a wall with the arches that stand in it"),
                    Button(ArchEditing.Stones, "Stones", "Make every stone its own solid, numbered from the left foot"),
                ],
            ]))))],
        },
    };
}
