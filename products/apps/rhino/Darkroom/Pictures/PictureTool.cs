using System.Globalization;
using Darkroom.Filmstrips;
using Darkroom.Styles;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rhino.Render;
using Wacton.Unicolour;

namespace Darkroom.Pictures;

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
    internal sealed record Isolated(EffectChain Stack, Coverage Mask, bool DimOutside, Unicolour Outline, Option<OverlayHatch> Hatch = default) : PictureKind {
        internal const float Boundary = 0.5f;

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
    public static readonly PartBy Material = new("Part.Material", PlaneRole.MaterialId, static source => source is CoverageSource.Materials);
    public static readonly PartBy Object = new("Part.Object", PlaneRole.ObjectId, static source => source is CoverageSource.Objects);
    public static readonly PartBy Light = new("Pill.Light", None, static source => source is CoverageSource.Light { Channel: var channel } && channel == EdgeChannel.Luma);
    public static readonly PartBy Distance = new("Pill.Distance", PlaneRole.Depth, static source => source is CoverageSource.Distance);
    public static readonly PartBy Hue = new("Part.Hue", None, static source => source is CoverageSource.Color);
    public static readonly PartBy Gradient = new("Part.Gradient", None, static source => source is CoverageSource.Ramp);

    public string Caption { get; }
    internal Option<PlaneRole> Guide { get; }

    [UseDelegateFromConstructor]
    public partial bool Matches(CoverageSource source);

    public bool Available(GradedFrame frame) => Guide.ForAll(role => role == PlaneRole.Depth ? frame.DepthRange.IsSome : frame.CanIdentify(role));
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
    internal sealed record Compare(FrameKey By, CompareSide Against) : PictureTool;
    internal sealed record Stops : PictureTool;
    internal sealed record Frame(FrameRatio Ratio) : PictureTool {
        public bool SafeFrames { get; init; }
    }
    internal sealed record Part(Guid Effect, PartBy By) : PictureTool {
        internal int Occurrence { get; init; }
    }
    internal sealed record Vary(Guid Effect, Key Setting) : PictureTool;
    internal sealed record HuePick(Guid Effect) : PictureTool;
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
                .Bind(visible => visible.Find(layer.Id).ToFin(Fault.Of(FinishingReason.Missing, layer.Id)).Bind(effect =>
                    visible.Applied(new EffectEdit.Replace(effect with { On = layer.Mode is not LayerProof.Bypassed }))))
                .IfFail(stack),
        };
}

internal enum LayerProof { Enabled, Bypassed, Difference }

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CompareControls {
    internal static Option<string> ChannelName(RenderChannel channel, CultureInfo culture)
        => channel switch {
            RenderChannel.Standard { Channel: RenderWindow.StandardChannels.NormalXYZ } => Some(Wording.Write(culture, "Compare.Normal")),
            RenderChannel.Standard { Channel: RenderWindow.StandardChannels.ObjectIds } => Some(Wording.Write(culture, "Files.Layer.Objects")),
            RenderChannel.Standard { Channel: RenderWindow.StandardChannels.MaterialIds } => Some(Wording.Write(culture, "Files.Layer.Materials")),
            RenderChannel.Standard or RenderChannel.Custom => None,
        };

    internal static Seq<Row<Workspace>> Rows(Workspace workspace, PictureTool.Compare compare, CultureInfo culture) {
        string model = Wording.Write(culture, "Pill.Model");
        Workspace Adjust(Workspace held, Func<PictureTool.Compare, PictureTool.Compare> change)
            => held.View.Held<PictureTool.Compare>().Map(active => held.Tooled(Some<PictureTool>(change(active)))).IfNone(held);
        Row<Workspace> Sided(string name, CompareSide side)
            => Row.Change<Workspace>(name, held => Adjust(held, active => active with { Against = side })) with {
                Emphasis = side == compare.Against ? Emphasis.Primary : Emphasis.Standard,
            };
        Seq<RenderChannel> present = workspace.Picture.Frame.Map(static frame => frame.Channels).IfNone([]);
        Seq<Row<Workspace>> channels = present.Choose(channel =>
            ChannelName(channel, culture).Map(label => Sided(label, new CompareSide.Channel(channel))));
        Seq<(string Label, FrameKey Key)> axes = [
            ("Compare.LeftRight", compare.By is FrameKey.Line vertical && vertical.Across.IsUpright ? vertical : new FrameKey.Line(new UnitLine(UnitPoint.Bottom, UnitPoint.Top))),
            ("Compare.TopBottom", compare.By is FrameKey.Line horizontal && !horizontal.Across.IsUpright
                ? horizontal : new FrameKey.Line(new UnitLine(UnitPoint.Leading, UnitPoint.Trailing))),
            ("Pill.Light", compare.By is FrameKey.Light ? compare.By : new FrameKey.Light()),
            .. workspace.Picture.Frame.Bind(static frame => frame.DepthRange)
            .Map(depth => ("Pill.Distance", Key: compare.By is FrameKey.Distance ? compare.By
                : new FrameKey.Distance(workspace.Picture.Frame.Bind(frame => frame.DistanceAt(workspace.View.Spot))
                    .Filter(distance => distance >= depth.Near && distance <= depth.Far)
                    .IfNone(() => UnitsNet.Length.FromMeters((depth.Near.Meters + depth.Far.Meters) / 2d))))).ToSeq(),
        ];
        Seq<Row<Workspace>> dividers = axes.Map<Row<Workspace>>(choice => Row.Change<Workspace>(Wording.Write(culture, choice.Label),
            held => Adjust(held, active => active with { By = choice.Key })) with {
            Emphasis = choice.Key == compare.By ? Emphasis.Primary : Emphasis.Standard,
        });
        Seq<Row<Workspace>> looks = workspace.Looks.Stacks.Map(look => Sided(look.DisplayName(culture), new CompareSide.Look(look.Id)));
        return [
            Overlays.Said(Wording.Write(culture, "Pill.Compare")),
            Sided(Wording.Write(culture, "Pill.Render"), new CompareSide.Plain()),
            .. workspace.Picture.RegisteredPrevious.IsSome ? Seq(Sided(Wording.Write(culture, "Pill.Last"), new CompareSide.Prior())) : [],
            .. workspace.Picture.LiveViewport.Map<Row<Workspace>>(viewport => Row.Run<Workspace>(model, held =>
                from current in ViewportComparison.CurrentOf(held.Document, new ViewportTarget.Active())
                from selected in when(current.ViewportId == viewport, Workspace.Write(held.Document, view =>
                    Adjust(held with { View = view }, active => active with {
                        Against = new CompareSide.Model(current.Mode.Id, current.ViewportId),
                    }).View)).As()
                select unit) with {
                    Emphasis = compare.Against is CompareSide.Model ? Emphasis.Primary : Emphasis.Standard,
                }).ToSeq(),
            new Group<Workspace>(looks) {
                Key = new Key.Named(nameof(CompareSide.Look)),
                Name = (compare.Against is CompareSide.Look look ? workspace.Looks.FindStack(look.Id).Map(held => held.DisplayName(culture)) : None)
                    .IfNone(() => Wording.Write(culture, "Strip.Looks")),
                Folded = true,
                Shown = _ => !looks.IsEmpty,
            },
            new Group<Workspace>(channels) {
                Key = new Key.Named(nameof(RenderChannel)),
                Name = (compare.Against is CompareSide.Channel selectedChannel ? ChannelName(selectedChannel.Source, culture) : None)
                    .IfNone(() => Wording.Write(culture, "Compare.Channels")),
                Folded = true,
                Shown = _ => !channels.IsEmpty,
            },
            new Group<Workspace>(dividers) {
                Key = new Key.Named(nameof(FrameKey)),
                Name = Wording.Write(culture, axes.Find(choice => choice.Key == compare.By).Map(static choice => choice.Label).IfNone("Compare.LeftRight")),
                Folded = true,
            },
            Overlays.Done(culture),
        ];
    }
}
