using Darkroom.Interface;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Queue;
using NodaTime;
using NodaTime.TimeZones;
using Rasm.Metal;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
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
        Views = [DarkroomPanel.Definition, DarkroomSettings.Page],
        Commands = [DarkroomPanel.Open, .. DarkroomCommands.All, OutputCapture.Command, .. OutputExport.Commands, .. QueueCommands.All],
        Instrumentation = [PassEncoder.InstrumentationName],
        Load = [DarkroomEffect.Snapshots, DarkroomEffect.Requested, LookLibrary.FollowSaves, DarkroomPanel.Interface.Follow(QueueRun.Observe), QueueRun.Offered],
    };
}
