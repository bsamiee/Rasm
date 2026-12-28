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

// --- [TYPES] ---------------------------------------------------------------------------

[Guid("6ee5c6bf-6d11-4e52-83e0-5f1b0d840ed5")]
internal sealed record PlugInSettings : IDomains<PlugInSettings> {
    public static Seq<DomainRule<PlugInSettings>> Domains { get; } = [DomainRule.Of(static (PlugInSettings settings) => settings.Looks,
        static _ => new FileRules(FileChoice.Folder))];

    public QueueSettings Queue { get; init; } = new();
    [Range(1, int.MaxValue)] public int Samples { get; init; } = 32;
    [DisplayName("Denoise completed renders")] public bool DenoiseCompleted { get; init; } = true;
    [DisplayName("Studio looks folder")] public Option<FolderPath> Looks { get; init; }

    private static IO<Preference<PlugInSettings>> Opened
        => IO.lift(static () => Preference.Current(new Key.Named(nameof(PlugInSettings)), new PlugInSettings()));

    public static Preference<PlugInSettings> Stored { get; } =
        Preference.Of(Opened.Bind(static preference => preference.Read), static settings => Opened.Bind(preference => preference.Write(settings)));

    public static HostView.Page Page { get; } = new() {
        Identity = typeof(PlugInSettings),
        Presentation = new(nameof(Darkroom)),
        Kind = PageDialog.Options,
        Children = [Group.Derived<PlugInSettings>().In(DarkroomPlugIn.Clock, static _ => Stored.State)],
    };
}
