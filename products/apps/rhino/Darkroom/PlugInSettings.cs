using System.ComponentModel.DataAnnotations;
using Darkroom.Queue;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Panels;
using Rasm.RhinoCommon.PlugIns.HostViews;
using Rasm.RhinoCommon.Render;
using Rasm.Storage.Files;

namespace Darkroom;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record PlugInSettings : IDomains<PlugInSettings> {
    public static Seq<DomainRule<PlugInSettings>> Domains { get; } = [DomainRule.Of(static (PlugInSettings settings) => settings.Looks,
        static _ => new FileRules(FileChoice.Folder))];

    public static Preference<PlugInSettings> Stored { get; } = Preference.Current(new PlugInSettings());

    internal static StateReading<Seq<PresetLocation>> Locations { get; } = new(
        Stored.Read.Map(static settings => Seq<PresetLocation>(RenderSettingsSource.Stored, new PresetLocation.User())
            + settings.Looks.Map<PresetLocation>(static folder => new PresetLocation.Shared(folder)).ToSeq()),
        Stored.State.Changed);

    public static HostView.Page Page { get; } = HostedGroups.Page(Stored, nameof(Darkroom), DarkroomPlugIn.Clock);

    public QueueSettings Queue { get; init; } = new();
    [Display(Name = "Denoise completed renders")] public bool DenoiseCompleted { get; init; } = true;
    [Display(Name = "Studio looks folder")] public Option<FolderPath> Looks { get; init; }
}
