using Arches.Interaction;
using Arches.Masonry;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.UI.Interfaces;
using Rhino.PlugIns;

namespace Arches;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal abstract class ArchesPlugIn : IDefined<PlugInDefinition> {
    internal static TimeProvider Clock { get; } = TimeProvider.System;

    public static PlugInDefinition Definition { get; } = new() {
        LoadTime = PlugInLoadTime.AtStartup,
        Views = [ArchesPanel.Interface.Panel, ArchProportions.Page],
        Commands = [ArchCommand.Definition],
        Load = [ArchesPanel.Interface.Follow],
        Toolbars = new RuiFile {
            Containers = [new ToolbarContainer(new Presentation(nameof(Arches)), IterableNE.create(new ToolbarTab(new ToolbarDefinition(new Presentation(nameof(Arches)),
                (PropertyItems.Of(ArchCommand.Definition, ArchCommand.Type) with {
                    Alternate = [ArchCommand.BothSides.To(value: true)],
                    Grouped = static type => new Presentation(type.Family.Key) { Caption = Item.Named(unit, type.Family).Name },
                    Presented = static type => new Presentation(type.Key) {
                        Caption = Item.Named(unit, type).Name,
                        Help = type.Help,
                        Icon = new IconResource.Embedded(typeof(ArchesPlugIn).Assembly, $"{type.Key}.svg"),
                    },
                }).Groups))))],
        },
    };
}
