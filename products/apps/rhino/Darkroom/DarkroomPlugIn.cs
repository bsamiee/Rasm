using Darkroom.Interface;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Queue;
using Rasm.Metal;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rhino.PlugIns;

namespace Darkroom;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal abstract class DarkroomPlugIn : IDefined<PlugInDefinition> {
    internal static TimeProvider Clock { get; } = TimeProvider.System;

    public static PlugInDefinition Definition { get; } = new() {
        LoadTime = PlugInLoadTime.AtStartup,
        Views = [DarkroomPanel.Interface.Panel, DarkroomSettings.Page],
        Commands = [DarkroomPanel.Open, OutputCapture.Command, .. OutputExport.Commands, .. QueueCommands.All],
        Instrumentation = [PassEncoder.InstrumentationName],
        Load = [DarkroomEffect.Snapshots, DarkroomEffect.Requested, QueueRun.Offered],
    };
}
