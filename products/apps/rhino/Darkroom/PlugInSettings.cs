using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Darkroom.Queue.Runs;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Storage.Files;

namespace Darkroom;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record PlugInSettings : IDomains<PlugInSettings> {
    public static Seq<DomainRule<PlugInSettings>> Domains { get; } = [DomainRule.Of(static (PlugInSettings settings) => settings.Looks,
        static _ => new FileRules(FileChoice.Folder))];

    public QueueSettings Queue { get; init; } = new();
    [Range(1, int.MaxValue)] public int Samples { get; init; } = 32;
    [DisplayName("Denoise completed renders")] public bool DenoiseCompleted { get; init; } = true;
    [DisplayName("Studio looks folder")] public Option<FolderPath> Looks { get; init; }

    public static Preference<PlugInSettings> Stored { get; } = Preference.Current(new PlugInSettings());

    internal static StateReading<Seq<PresetLocation<T>>> Locations<T>(Seq<Preset<T>> stock) where T : notnull
        => new(Stored.Read.Map(settings => Seq<PresetLocation<T>>(
                new PresetLocation<T>.Stock(stock), new PresetLocation<T>.Document(RenderSettingsSource.Stored), new PresetLocation<T>.User())
                + settings.Looks.Map<PresetLocation<T>>(static folder => new PresetLocation<T>.Shared(folder)).ToSeq()),
            Stored.State.Changed);

    public static HostView.Page Page { get; } = HostedGroups.Page(Stored, nameof(Darkroom), DarkroomPlugIn.Clock);
}
