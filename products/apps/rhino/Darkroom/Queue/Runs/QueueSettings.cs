using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Imaging.Pixels;
using Rasm.Processes;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Queues;
using Rasm.Storage.Files;

namespace Darkroom.Queue.Runs;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record QueueSettings : IDomains<QueueSettings> {
    private static readonly NamePart s_queue = NamePart.Create("Queue");

    public static Seq<DomainRule<QueueSettings>> Domains { get; } = [
        DomainRule.Of(static (QueueSettings settings) => settings.After,
            static _ => Seq<MachinePower>(new MachinePower.Sleep(), new MachinePower.ShutDown(NodaTime.Duration.FromMinutes(1)))),
        DomainRule.Of(static (QueueSettings settings) => settings.Folder, static _ => new FileRules(FileChoice.Folder)),
    ];

    [DisplayName("Folder shared with other Macs")] public Option<FolderPath> Folder { get; init; }
    [DisplayName("Render views other Macs queue")] public bool Stays { get; init; }
    [DisplayName("When a view fails")] public JobFailure Failure { get; init; } = new JobFailure.Last();
    [DisplayName("Tries to open a model before a view is given up"), Range(0, int.MaxValue)] public int Retries { get; init; } = 3;
    [DisplayName("Wait before another try")] public NodaTime.Duration Delay { get; init; } = NodaTime.Duration.FromSeconds(1);
    [DisplayName("Look for new work every")] public NodaTime.Duration Interval { get; init; } = NodaTime.Duration.FromSeconds(3);
    [DisplayName("Take over a view when its Mac is silent for")] public NodaTime.Duration Silence { get; init; } = NodaTime.Duration.FromSeconds(30);
    [DisplayName("Frames of every view to render first, for an estimate"), Range(0, int.MaxValue)] public int Lead { get; init; } = 2;
    [DisplayName("Keep this Mac awake while rendering")] public bool KeepAwake { get; init; } = true;
    [DisplayName("After the last view")] public Option<MachinePower> After { get; init; }
    [DisplayName("Notices")] public NoticeSettings Notices { get; init; } = NoticeSettings.Default;
    [DisplayName("Disk space to leave free, in bytes")] public long FreeSpace { get; init; } = 256L << 20;
    [DisplayName("Longest side of a kept preview, in pixels"), Range(1, int.MaxValue)] public int PreviewSide { get; init; } = PixelExtent.Reference.Width;

    internal static IO<QueueSettings> Read => PlugInSettings.Stored.Read.Map(static settings => settings.Queue);

    internal IO<FolderPath> Location => IO.lift(() => Folder.Match(Some: Fin.Succ, None: static () => Session.PlugIn.Bind(static plugin => FolderPath.From(plugin.SettingsDirectory))));

    internal IO<RenderQueue> Queue => Location.Bind(static folder => IO.lift(() => folder.Subfolder([s_queue]))).Map(RenderQueue.In);
}
