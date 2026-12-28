using Darkroom.Cameras;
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

namespace Darkroom;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal abstract class DarkroomPlugIn : IDefined<PlugInDefinition> {
    internal static TimeProvider Clock { get; } = TimeProvider.System;
    internal static Instant Now => Clock.GetCurrentInstant();
    internal static DateTimeZone Zone => BclDateTimeZone.FromTimeZoneInfo(Clock.LocalTimeZone);
    internal static LocalDate Today => Clock.GetLocalNow().DateTime.ToLocalDateTime().Date;

    public static PlugInDefinition Definition { get; } = new() {
        Views = [FinishingPanel.Definition, PlugInSettings.Page],
        Commands = [FinishingPanel.Interface.Open, .. GradeCommands.All, OutputCapture.Command, OutputExport.Command, ReferenceSetups.Command, CameraCommands.Camera, .. QueueCommands.All],
        Logger = PlugInTelemetry.Logger(MetalRenderer.InstrumentationName),
        Startup = [GradeEffect.Snapshots, GradeEffect.Requested, LookLibrary.Follow, FinishingPanel.Interface.Follow(QueueInspection.Observe), QueueRun.Offered],
    };
}
