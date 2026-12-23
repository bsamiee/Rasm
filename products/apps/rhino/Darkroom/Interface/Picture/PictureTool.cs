using Darkroom.Interface.Filmstrips;
using Darkroom.Interface.Grading;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Editing;
using Wacton.Unicolour;

namespace Darkroom.Interface.Picture;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record CompareSide {
    internal sealed record Plain : CompareSide;
    internal sealed record Prior : CompareSide;
    internal sealed record Look(Guid Id) : CompareSide;
    internal sealed record Model(Guid Mode, Guid Viewport) : CompareSide;
    internal sealed record Channel(RenderChannel Source) : CompareSide;
}

internal closed record PictureKind {
    internal sealed record Graded(EffectChain Stack) : PictureKind;
    internal sealed record Plain : PictureKind;
    internal sealed record Stops(EffectChain Stack, Unicolour Above, float BurnStops = ScopeKind.BurnStops, float Step = ScopeKind.ContourInterval) : PictureKind;
    internal sealed record Keyed(EffectChain Stack, FrameKey Key, CompareSide Against) : PictureKind;
    internal sealed record Isolated(EffectChain Stack, Coverage Mask, bool DimOutside, Unicolour Outline, Option<IsolationHatch> Hatch = default) : PictureKind {
        public Option<Guid> Effect { get; init; }
    }
    internal sealed record Film(EffectChain Stack, Guid Effect, DifferenceGain Gain, bool LightTheme) : PictureKind {
        internal Option<PixelExtent> Analysis { get; init; }
    }
    internal sealed record Channel(RenderChannel Source) : PictureKind;
    internal sealed record ModelCapture(CameraView Camera, Guid Mode) : PictureKind;
}

[SmartEnum]
internal sealed partial class PartBy {
    public static readonly PartBy Material = new("Part.Material", GuideRole.MaterialId, static source => source is CoverageSource.Materials);
    public static readonly PartBy Object = new("Part.Object", GuideRole.ObjectId, static source => source is CoverageSource.Objects);
    public static readonly PartBy Light = new("Pill.Light", None, static source => source is CoverageSource.Light { Channel: var channel } && channel == EdgeChannel.Luma);
    public static readonly PartBy Distance = new("Pill.Distance", GuideRole.Depth, static source => source is CoverageSource.Distance);
    public static readonly PartBy Hue = new("Part.Hue", None, static source => source is CoverageSource.Color);
    public static readonly PartBy Gradient = new("Part.Gradient", None, static source => source is CoverageSource.Ramp);

    public string Caption { get; }
    internal Option<GuideRole> Guide { get; }

    [UseDelegateFromConstructor]
    public partial bool Matches(CoverageSource source);

    public bool Available(GradedFrame frame) => Guide.ForAll(role => role == GuideRole.Depth ? frame.DepthRange.IsSome : frame.CanIdentify(role));
}

[SmartEnum]
internal sealed partial class VaryBy {
    public static readonly VaryBy Place = new("Vary.Place");
    public static readonly VaryBy Distance = new("Pill.Distance");
    public static readonly VaryBy Light = new("Pill.Light");
    public static readonly VaryBy Patches = new("Vary.Patches");
    public static readonly VaryBy Frames = new("Vary.Frames");
    public static readonly VaryBy Unlike = new("Vary.Unlike");

    public string Caption { get; }
}

internal closed record PictureTool {
    internal sealed record Light : PictureTool;
    internal sealed record Strip(TestStrip Bands) : PictureTool;
    internal sealed record Compare(FrameKey By, CompareSide Against) : PictureTool {
        internal static bool IsVertical(FrameKey.Line line)
            => float.Abs(line.Across.To.Vector.Y - line.Across.From.Vector.Y) >= float.Abs(line.Across.To.Vector.X - line.Across.From.Vector.X);
    }
    internal sealed record Stops : PictureTool;
    internal sealed record Frame(FrameRatio Ratio) : PictureTool {
        public bool SafeFrames { get; init; }
    }
    internal sealed record Part(Guid Effect, PartBy By) : PictureTool {
        internal int Occurrence { get; init; }
    }
    internal sealed record Vary(Guid Effect, Key Setting) : PictureTool;
    internal sealed record HuePick(Guid Effect, Key Setting) : PictureTool;
    internal sealed record Changes : PictureTool;
    internal sealed record Layers : PictureTool {
        public HashSet<Key> Hidden { get; init; }
        public Option<RenderChannel> Channel { get; init; }
    }
}

internal closed record PicturePreview {
    internal sealed record Chain(EffectChain Stack) : PicturePreview;
    internal sealed record Layer(Guid Id, LayerProof Mode) : PicturePreview;

    internal EffectChain Applied(EffectChain stack)
        => this switch {
            Chain chain => chain.Stack,
            Layer layer => (layer.Mode is LayerProof.Enabled ? stack.Through(layer.Id) : stack)
                .Bind(visible => visible.Find(layer.Id).ToFin(Fault.Of(DarkroomReason.Missing, layer.Id)).Bind(effect =>
                    visible.Applied(new EffectEdit.Replace(effect with { On = layer.Mode is not LayerProof.Bypassed }))))
                .IfFail(stack),
        };
}

internal enum LayerProof { Enabled, Bypassed, Difference }
