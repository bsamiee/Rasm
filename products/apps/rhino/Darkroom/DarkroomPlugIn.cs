using Darkroom.Interface;
using Darkroom.Interface.Materials;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using Darkroom.Queue;
using NodaTime.TimeZones;
using NodaTime;
using Rasm.Metal;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Materials;
using Rhino.PlugIns;

namespace Darkroom;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal abstract class DarkroomPlugIn : IDefined<PlugInDefinition> {
    internal static TimeProvider Clock { get; } = TimeProvider.System;
    internal static Instant Now => Clock.GetCurrentInstant();
    internal static DateTimeZone Zone => BclDateTimeZone.FromTimeZoneInfo(Clock.LocalTimeZone);
    internal static LocalDate Today => Clock.GetLocalNow().DateTime.ToLocalDateTime().Date;

    public static PlugInDefinition Definition { get; } = new() {
        LoadTime = PlugInLoadTime.AtStartup,
        Views = [DarkroomPanel.Definition, MaterialsPanel.Definition, DarkroomSettings.Page],
        Registered = [Registrations.Content<MetalMaterial>()],
        Commands = [DarkroomPanel.Open, MaterialsPanel.Open, .. DarkroomCommands.All, OutputCapture.Command, .. OutputExport.Commands, .. QueueCommands.All],
        Instrumentation = [PassEncoder.InstrumentationName],
        Load = [DarkroomEffect.Snapshots, DarkroomEffect.Requested, LookStorage.Follow, DarkroomPanel.Interface.Follow(QueueInspection.Observe), QueueRun.Offered],
    };
}
