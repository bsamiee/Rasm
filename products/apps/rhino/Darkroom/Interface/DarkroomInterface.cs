using System.Reflection;
using System.Runtime.InteropServices;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.UI.Interfaces;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using Rhino;

namespace Darkroom.Interface;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class DarkroomInterface {
    private static readonly Easing s_motion = Easing.Validated(0.22d, 0.8d, 0.24d, 1d).ThrowIfFail();
    private static readonly Assembly s_icons = typeof(DarkroomInterface).Assembly;

    public static Interface<DarkroomState> Definition { get; } = new(
        Page("Picture", EffectRows.Groups, EffectRows.Stand, LookRows.Save),
        Page("Views", QueueRows.Groups, QueueRows.Settings),
        Page("Files", OutputRows.Groups, OutputRows.Export, OutputRows.Marked)) {
        Panes = [
            DarkroomPanes.Tiles, DarkroomPanes.Pill, DarkroomPanes.Film, DarkroomPanes.Views, DarkroomPanes.Levels,
            DarkroomPanes.Legend, DarkroomPanes.Reading, DarkroomPanes.Loupe, DarkroomPanes.Wall],
        Commands = [
            Row.Of(static (DarkroomState room) => room.View.Plain) with { Keys = Some<Shortcut>(new Shortcut.Held('\\') { Modifiers = KeyModifiers.None }) },
            Row.Of(static (DarkroomState room) => room.View.Loupe) with { Keys = Some<Shortcut>(new Shortcut.Held('z') { Modifiers = KeyModifiers.Option }) },
            Row.Change("Close wall", static (DarkroomState room) => room.Shut) with {
                Keys = Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.Escape) { Modifiers = KeyModifiers.None }),
                Shown = static room => room.Walled,
            }],
        Hide = Some<Shortcut>(new Shortcut.Pressed('/')),
        Search = Some<Shortcut>(new Shortcut.Pressed('k') { Modifiers = KeyModifiers.Primary | KeyModifiers.Option }),
        Dropped = Some<Func<DarkroomState, Seq<FileSystemInfo>, Fin<IO<Unit>>>>(static (room, files) => files.Traverse(static file => FilePath.From(file.FullName)).As().Bind(paths => room.Taking(paths))),
        Theme = static (_, host) => Over(host),
    };

    public static Theme Over(Theme host)
        => host with {
            Metrics = host.Metrics with { Control = 30f, Stated = [(Gap.Inner, 3f), (Gap.Group, 10f), (Gap.Float, 6f), (Gap.Inset, 6f)] },
            TypeScale = host.TypeScale with {
                Size = 12.5f,
                Stated = host.TypeScale.Stated
                    .AddOrUpdate(TypeRole.Title, new TypeStyle(Step: 4, Weight: 640, Ink.Strong) { Case = TextCase.Upper })
                    .AddOrUpdate(TypeRole.Figure, new TypeStyle(Step: 11, Weight: 300, Ink.Strong) { Tabular = true }),
            },
            Rounding = host.Rounding with { Share = 0.1f, Most = 3f },
            Timing = host.Timing with {
                Tone = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(160), s_motion),
                Move = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(460), s_motion),
            },
            Wash = new Wash(Height: 0.3f, Strength: 0.28f),
            Tiers = host.Tiers.AddOrUpdateRange(Seq(Tier.Strip, Tier.Tag, Tier.Card).Map(static tier => (tier, TierStyle.Standard[tier]))),
        };

    private static Tool<DarkroomState> Page(string name, Seq<Group<DarkroomState>> groups, params Seq<Command<DarkroomState>> actions)
        => new(name, groups) { Hue = static room => room.Picture.Lit, Icon = Icon.Embedded(s_icons, name).ToOption(), Actions = actions };
}

[Guid("4ec27339-5b71-4c7e-91f0-86a34cf050d3")]
public sealed class DarkroomPanel(RhinoDoc document) : DefinedPanel<DarkroomPanel>(document), IDefined<HostView.Panel> {
    internal static RhinoInterface<DarkroomState> Interface { get; } =
        new(typeof(DarkroomPanel), DarkroomInterface.Definition, DarkroomState.Of) { Clock = DarkroomPlugIn.Clock, Model = DarkroomModel.Of, PointerDepth = true };

    public static HostView.Panel Definition { get; } = Interface.Panel;

    internal static CommandDefinition Open { get; } = new(nameof(Darkroom), new CommandInput.Document(static run => Interface.Toggle(run.Document)));

    internal static IO<Option<TAnswer>> Asked<TAnswer>(RhinoDoc doc, Question<TAnswer> question) where TAnswer : notnull
        => Interface.Show(doc).Bind(shown => shown.Session.Ask(question));
}
