using Darkroom.Grading;
using Darkroom.Looks;
using Darkroom.Output.Formats;
using Darkroom.Output;
using Darkroom.Queue.Planning;
using Darkroom.Queue.Runs;
using Darkroom.Queue;
using NodaTime.TimeZones;
using NodaTime;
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
        Views = [FinishingPanel.Definition, PlugInSettings.Page],
        Commands = [FinishingPanel.Interface.Open, .. GradeCommands.All, OutputCapture.Command, .. OutputExport.Commands, .. QueueCommands.All],
        Logger = PlugInTelemetry.Logger(MetalRenderer.InstrumentationName),
        Load = [GradeEffect.Snapshots, GradeEffect.Requested, LookLibrary.Follow, FinishingPanel.Interface.Follow(QueueInspection.Observe), QueueRun.Offered],
    };
}
