using Darkroom.Cameras;
using Darkroom.Grading;
using Darkroom.Looks;
using Darkroom.Output;
using Darkroom.Output.Formats;
using Darkroom.Pictures;
using Darkroom.Queue;
using Darkroom.Styles;
using NodaTime;
using NodaTime.TimeZones;
using Rasm.Metal;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render;

namespace Darkroom;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

internal abstract class DarkroomPlugIn : IDefined<PlugInDefinition> {
    internal static TimeProvider Clock { get; } = TimeProvider.System;

    private static readonly Lazy<PlugInDefinition> s_definition = new(static () => new PlugInDefinition {
        Registered = [RenderRegistrations.DefinedEffect<GradeEffect>()],
        Views = [FinishingPanel.Definition, PlugInSettings.Page],
        Commands = [FinishingPanel.Interface.Open, Overlays.Command, .. GradeCommands.All, OutputCapture.Command, OutputExport.Command, LightingSetups.Command, ViewportStyleEditor.Command, SceneLighting.Command, CameraCommands.Camera, QueueCommands.Queue],
        Stored = [ValueHistory.Archive],
        Logger = PlugInTelemetry.Logger(MetalRenderer.InstrumentationName),
        Startup = [
            GradeEffect.Snapshots, GradeEffect.Requested, LookLibrary.Follow,
            IO.lift(static () => SolvedMatter.Follow).Bind(identity),
            DocumentEvents.Closing.WithHeadless().Marks().Within(static serial => IO.lift(() => PictureCache.Closed(serial))),
            FinishingPanel.Interface.Follow(QueueInspection.Observe), QueueRun.Follow, SkyLighting.Stored,
            DocumentEvents.Each(static doc => SkyLighting.Follow(doc)),
        ],
    });

    internal static Instant Now => Clock.GetCurrentInstant();
    internal static DateTimeZone Zone => BclDateTimeZone.FromTimeZoneInfo(Clock.LocalTimeZone);
    internal static LocalDate Today => Clock.GetLocalNow().DateTime.ToLocalDateTime().Date;

    public static PlugInDefinition Definition => s_definition.Value;
}
