using System.ComponentModel.DataAnnotations;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Darkroom.Queue.Runs;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Storage.Files;

namespace Darkroom;

// --- [MODELS] --------------------------------------------------------------------------

[Guid("6ee5c6bf-6d11-4e52-83e0-5f1b0d840ed5")]
internal sealed record DarkroomSettings : IDomains<DarkroomSettings> {
    public static Seq<DomainRule<DarkroomSettings>> Domains { get; } = [DomainRule.Of(static (DarkroomSettings settings) => settings.Looks,
        static _ => new FileRules(FileChoice.Folder))];

    public QueueSettings Queue { get; init; } = new();
    [Range(1, int.MaxValue)] public int Samples { get; init; } = 32;
    [DisplayName("Denoise completed renders")] public bool DenoiseCompleted { get; init; } = true;
    [DisplayName("Studio looks folder")] public Option<FolderPath> Looks { get; init; }

    // --- [STORAGE]

    private static IO<Preference<DarkroomSettings>> Opened
        => IO.lift(static () => SettingsNode.Current.Map(static node => Preference.Of(node, new Key.Named(nameof(DarkroomSettings)), new DarkroomSettings())));

    public static Preference<DarkroomSettings> Stored { get; } =
        Preference.Of(Opened.Bind(static preference => preference.Read), static settings => Opened.Bind(preference => preference.Write(settings)));

    // --- [VIEWS]

    public static HostView.Page Page { get; } = new() {
        Identity = typeof(DarkroomSettings),
        Presentation = new(nameof(Darkroom)),
        Kind = PageDialog.Options,
        Children = [Group.Derived<DarkroomSettings>().In(DarkroomPlugIn.Clock, static _ => Stored.State)],
    };
}
