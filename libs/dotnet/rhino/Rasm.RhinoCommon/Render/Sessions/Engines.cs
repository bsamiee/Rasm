using System.Drawing;
using Rasm.RhinoCommon.Render.Content;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Render;
using Rhino.UI;

namespace Rasm.RhinoCommon.Render.Sessions;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RenderWork(IO<Unit> Render) {
    public Option<Func<Guid, IO<bool>>> Ready { get; init; }
    public Option<Func<bool, IO<Unit>>> Pause { get; init; }
}

public sealed record RenderEngine(
    LocalizeStringPair Caption,
    Seq<RenderChannel> Channels,
    Func<RenderStart, Option<Size>, RenderWindow, DefinedChangeFeed, IO<RenderWork>> Open) {

    // --- [ROWS]

    public bool HostWireframe { get; init; }
    public QueuePolicy Queue { get; init; } = QueuePolicy.Render;
    public Option<RenderChannel> InitialChannel { get; init; }
    public Seq<SerializerRow> Serializers { get; init; }
    public Seq<NamedValue> DecalDefaults { get; init; }
    public Option<Func<Seq<NamedValue>, IO<Seq<NamedValue>>>> EditDecal { get; init; }
    public Option<Func<RhinoDoc, Material, IO<Material>>> AssignMaterial { get; init; }
    public Option<Func<RhinoDoc, Material, IO<Material>>> EditMaterial { get; init; }
    public Option<Func<RhinoDoc, Material, IO<Material>>> CreateMaterial { get; init; }
    public Option<Func<bool, IO<Unit>>> Current { get; init; }
    public Func<Seq<FileType>, Seq<FileType>> OutputTypes { get; init; } = identity;
    public Func<RenderContent, bool> Choosable { get; init; } = static _ => true;

    // --- [CHANNELS]

    internal Seq<RenderChannel> RenderChannels => toSeq((Channels + InitialChannel.ToSeq()).DistinctBy(static channel => channel.Id));

    internal Seq<Guid> SupportedChannels
        => RenderChannels.Bind(static channel => channel.Switch(
            standard: static value => Effects.Channels.Components(value.Channel).Map(RenderWindow.ChannelId),
            custom: static value => Seq(value.Id))).Distinct();

    // --- [MATERIALS]

    internal static (bool Pressed, Material Material) Pressed(Option<Func<RhinoDoc, Material, IO<Material>>> button, RhinoDoc doc, Material material)
        => Session.Run(button.Traverse(press => press(doc, material)).As(), Option<Material>.None)
            .Match(Some: static held => (true, held), None: () => (false, material));
}
