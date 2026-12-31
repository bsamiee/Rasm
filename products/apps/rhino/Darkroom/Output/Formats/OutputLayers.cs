using System.Globalization;
using System.Numerics;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.Render.Frames;
using Rhino.Render;

namespace Darkroom.Output.Formats;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class LayerReader {
    private static readonly ChannelNaming s_nuke =
        Layers("rgba", "z", "Pworld", Matrix4x4.Create(Vector4.UnitX, -Vector4.UnitZ, Vector4.UnitY, Vector4.UnitW), Matrix4x4.CreateScale(1f, 1f, -1f));

    public static readonly LayerReader Blender = new("blender",
        Layers("Combined", nameof(RenderGuide.Depth), "Position", Matrix4x4.Identity, Matrix4x4.Identity), view: false);

    public static readonly LayerReader NukeWorld = new("nuke-world", s_nuke, view: false);
    public static readonly LayerReader NukeView = new("nuke-view", s_nuke, view: true);

    public ChannelNaming Naming { get; }
    public bool View { get; }

    private static ChannelNaming Layers(string beauty, string depth, string position, Matrix4x4 fromZUp, Matrix4x4 viewAxes)
        => new(beauty, role => RenderGuide.For(role).Map(guide => guide.Map(depth: depth, normal: nameof(RenderGuide.Normal), albedo: "DiffCol", objectId: "IndexOB", materialId: "IndexMA")).IfNone(role.ToString),
            position, nameof(FrameLayerKind.InverseDepth), fromZUp, viewAxes) { MatteLayer = static role => RenderGuide.For(role).Map(static guide => guide.Channel.Channel.ToString()).IfNone(role.ToString) };
}

[SmartEnum<string>]
internal sealed partial class LayeredMode {
    public static readonly LayeredMode ByEffect = new("by-effect");
    public static readonly LayeredMode ByStage = new("by-stage");
    public static readonly LayeredMode MattesOnly = new("mattes-only");
}

[SmartEnum<string>]
internal sealed partial class MatteKind {
    public static readonly MatteKind Objects = new("objects", RenderWindow.StandardChannels.ObjectIds);
    public static readonly MatteKind Materials = new("materials", RenderWindow.StandardChannels.MaterialIds);

    public RenderWindow.StandardChannels Channel { get; }
}

internal closed record LayerKey {
    internal sealed record Beauty : LayerKey;
    internal sealed record Raw : LayerKey;
    internal sealed record Effect(Guid Id) : LayerKey;
    internal sealed record Stage(EffectStage Value) : LayerKey;
    internal sealed record Channel(RenderChannel Source) : LayerKey;
    internal sealed record Matte(MatteKind Kind) : LayerKey;
    internal sealed record InverseDepth : LayerKey;
    internal sealed record Position : LayerKey;

    public string Title(EffectChain stack, CultureInfo culture)
        => this switch {
            Beauty => Wording.Write(culture, "Files.Layer.Picture"),
            Raw => Wording.Write(culture, "Files.Layer.Render"),
            Effect { Id: var id } => stack.Find(id).Map(static effect => effect.Kind.Name).IfNone(() => id.ToString("D")),
            Stage { Value: var stage } => Wording.Write(culture, stage == EffectStage.SceneLight ? "Files.Layer.Light" : "Files.Layer.Print"),
            Channel { Source: RenderChannel.Standard { Channel: RenderWindow.StandardChannels.DistanceFromCamera } } =>
                Wording.Write(culture, "Files.Layer.Distance"),
            Channel { Source: RenderChannel.Standard { Channel: var standard } } => standard.ToString(),
            Channel { Source: RenderChannel.Custom { Name: var name } } => name,
            Matte { Kind: var kind } => Wording.Write(culture, kind == MatteKind.Objects ? "Files.Layer.Objects" : "Files.Layer.Materials"),
            InverseDepth => Wording.Write(culture, "Files.Layer.InverseDepth"),
            Position => Wording.Write(culture, "Files.Layer.Position"),
        };
}
