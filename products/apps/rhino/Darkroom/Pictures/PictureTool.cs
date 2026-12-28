using System.Drawing;
using System.Globalization;
using System.Numerics;
using Darkroom.Filmstrips;
using Darkroom.Grading;
using Darkroom.Queue;
using Darkroom.Styles;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.UI;
using Wacton.Unicolour;

namespace Darkroom.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record CompareSide {
    internal sealed record Plain : CompareSide;
    internal sealed record Prior : CompareSide;
    internal sealed record Look(Guid Id) : CompareSide;
    internal sealed record Model(Guid Mode, Guid Viewport) : CompareSide;
    internal sealed record Channel(RenderChannel Source) : CompareSide;

    internal string Title(Workspace workspace, CultureInfo culture)
        => (this switch {
            Look look => workspace.Looks.FindStack(look.Id).Map(held => held.DisplayName(culture)),
            Channel channel => toSeq(RenderGuide.Items).Find(guide => guide.Channel == channel.Source).Map(guide => EffectRows.GuideName(guide.Plane, culture)),
            Model => Some(Wording.Write(culture, "Pill.Model")),
            Prior => Some(Wording.Write(culture, "Pill.Last")),
            Plain => None,
        }).IfNone(() => Wording.Write(culture, "Pill.Render"));
}

internal closed record PictureKind {
    internal sealed record Graded(EffectChain Stack) : PictureKind;
    internal sealed record Stops(EffectChain Stack) : PictureKind;
    internal sealed record Keyed(EffectChain Stack, FrameKey Key, CompareSide Against) : PictureKind;
    internal sealed record Isolated(EffectChain Stack, Coverage Mask, bool DimOutside, Unicolour Outline, Option<OverlayHatch> Hatch = default) : PictureKind {
        internal const float Boundary = 0.5f;

        public Option<Guid> Effect { get; init; }
    }
    internal sealed record Film(EffectChain Stack, Guid Effect, DifferenceGain Gain, bool LightTheme) : PictureKind {
        internal Option<PixelExtent> Analysis { get; init; }
    }
    internal sealed record Channel(RenderChannel Source) : PictureKind;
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

    internal sealed record Compare(FrameKey By, CompareSide Against) : PictureTool {
        internal Seq<Row<Workspace>> Rows(Workspace workspace, CultureInfo culture) {
            Option<GradedFrame> frame = workspace.Picture.Frame;
            Seq<(string Label, FrameKey Key)> dividers = [
                ("Compare.LeftRight", Line(upright: true)), ("Compare.TopBottom", Line(upright: false)),
                ("Pill.Light", By is FrameKey.Light ? By : new FrameKey.Light()),
                .. frame.Bind(held => held.DepthRange.Map(depth => ("Pill.Distance", By is FrameKey.Distance ? By : new FrameKey.Distance(
                    held.DistanceAt(workspace.View.Spot).Filter(at => at >= depth.Near && at <= depth.Far).IfNone(() => (depth.Near + depth.Far) / 2d))))).ToSeq(),
            ];
            return [
                Overlays.Said(Wording.Write(culture, "Pill.Compare")),
                Sided(new CompareSide.Plain()),
                .. workspace.Picture.RegisteredPrevious.Map(_ => Sided(new CompareSide.Prior())).ToSeq(),
                .. workspace.Picture.LiveViewport.Map(viewport => Row.Run<Workspace>(Wording.Write(culture, "Pill.Model"), held =>
                    from current in ViewportComparison.CurrentOf(held.Document, new ViewportTarget.Active())
                    from selected in when(current.ViewportId == viewport, Workspace.Write(held.Document, view =>
                        Adjusted(held with { View = view }, active => active with { Against = new CompareSide.Model(current.Mode.Id, current.ViewportId) }).View)).As()
                    select unit).Chosen(Against is CompareSide.Model)).ToSeq(),
                Overlays.Folded(nameof(CompareSide.Look), Named<CompareSide.Look>("Strip.Looks"), workspace.Looks.Stacks.Map(look => Sided(new CompareSide.Look(look.Id)))),
                Overlays.Folded(nameof(RenderChannel), Named<CompareSide.Channel>("Compare.Channels"), toSeq(RenderGuide.Items)
                    .Filter(guide => frame.Exists(held => held.Channels.Exists(channel => channel == guide.Channel)))
                    .Map(guide => Sided(new CompareSide.Channel(guide.Channel)))),
                Overlays.Folded(nameof(FrameKey), Wording.Write(culture, dividers.Find(divider => divider.Key == By).Map(static divider => divider.Label).IfNone("Compare.LeftRight")),
                    dividers.Map(divider => Row.Change<Workspace>(Wording.Write(culture, divider.Label), held => Adjusted(held, active => active with { By = divider.Key }))
                        .Chosen(divider.Key == By))),
                Overlays.Done(culture),
            ];

            FrameKey Line(bool upright)
                => By is FrameKey.Line { Across: var across } && across.IsUpright == upright ? By
                    : new FrameKey.Line(upright ? new UnitLine(UnitPoint.Bottom, UnitPoint.Top) : new UnitLine(UnitPoint.Leading, UnitPoint.Trailing));

            Row<Workspace> Sided(CompareSide side)
                => Row.Change<Workspace>(side.Title(workspace, culture), held => Adjusted(held, active => active with { Against = side })).Chosen(side == Against);

            string Named<TSide>(string fallback) where TSide : CompareSide => Against is TSide ? Against.Title(workspace, culture) : Wording.Write(culture, fallback);

            static Workspace Adjusted(Workspace held, Func<Compare, Compare> change)
                => held.View.Held<Compare>().Map(active => held.Tooled(Some<PictureTool>(change(active)))).IfNone(held);
        }
    }

    internal sealed record Stops : PictureTool;

    internal sealed record Frame(FrameRatio Ratio) : PictureTool {
        public bool SafeFrames { get; init; }

        internal Seq<Row<Workspace>> Rows(Workspace workspace, CultureInfo culture) {
            Seq<FrameRatio> ratios = [new FrameRatio.Whole(), new FrameRatio.Crop(), .. FrameRatio.Formats];
            RenderSize chosen = workspace.Now.Size;
            Option<PrintResolution> print = workspace.Now.Print;
            Size view = workspace.Picture.Frame.Map(static picture => picture.Camera.Pixels).IfNone(Size.Empty);
            double aspect = workspace.View.Region.Filter(_ => Ratio is FrameRatio.Crop)
                .Map(area => (area.High.Vector - area.Low.Vector) * new Vector2(view.Width, view.Height)).Map(static span => (double)span.X / span.Y)
                .Filter(static value => value is > 0d and < double.PositiveInfinity).IfNone(() => Ratio.AspectAt(view));
            return [
                Overlays.Said(Wording.Write(culture, "Pill.Frame")),
                .. ratios.Map(ratio => Row.Run<Workspace>(ratio.Title(culture), held => Taken(held, ratio)).Chosen(ratio == Ratio)),
                Overlays.Folded(nameof(FrameRatio.Paper), Ratio is FrameRatio.Paper ? Ratio.Title(culture) : Wording.Write(culture, "Frame.Paper"),
                    FrameRatio.Sheets(culture, print.Map(static held => held.PerInch).IfNone(300d)).Map(sheet => Row.Run<Workspace>(sheet.Title(culture), held => Taken(held, sheet))
                        .Chosen(Ratio == sheet && chosen is RenderSize.Fixed output && output.Pixels == sheet.Pixels))),
                Overlays.Folded(nameof(RenderSize), chosen is RenderSize.Fixed selected ? Width(selected) : Wording.Write(culture, "Frame.Size"), [
                    Row.Run<Workspace>(Wording.Write(culture, "Frame.ViewportSize"), static held => Sized(held, new RenderSize.Viewport())).Chosen(chosen is RenderSize.Viewport),
                    .. FrameRatio.Presets(aspect).Map(preset => Row.Run<Workspace>(Width(preset), held => Sized(held, preset with { Print = print }))
                        .Chosen(chosen is RenderSize.Fixed current && current.Pixels == preset.Pixels)),
                ]),
                .. chosen is RenderSize.Fixed stated ? Printed(stated) : [],
                Row.Change<Workspace>(Wording.Write(culture, "Frame.Safe"), held => held.Tooled(Some<PictureTool>(this with { SafeFrames = !SafeFrames }))).Chosen(SafeFrames),
                Overlays.Done(culture),
            ];

            string Width(RenderSize.Fixed size) => Wording.Write(culture, "Frame.Width", ("width", size.Pixels.Width));

            Seq<Row<Workspace>> Printed(RenderSize.Fixed size) => [
                Row.Run<Workspace>(print.Map(held => Wording.Write(culture, "Frame.DensityValue", ("density", held.PerInch))).IfNone(() => Wording.Write(culture, "Frame.Density")), held =>
                    from density in Resolution(held)
                    from changed in StockDialog.Number(Wording.Write(culture, "Frame.Density"), Scale.Free.Above(1d), held.Document, Some(density.PerInch))
                    from sized in Ratio is FrameRatio.Paper paper ? Taken(held, paper with { Dpi = changed })
                        : Sized(held, size with { Print = Some(density with { PerInch = changed }) })
                    select unit),
                Overlays.Folded(nameof(UnitSystem), print.Map(static held => Named(held.Unit)).IfNone(() => Wording.Write(culture, "Frame.PrintUnits")),
                    Seq(UnitSystem.Inches, UnitSystem.Centimeters).Map(unit => Row.Run<Workspace>(Named(unit), held =>
                        Resolution(held).Bind(density => Sized(held, size with { Print = Some(density with { Unit = unit }) }))).Chosen(print.Exists(held => held.Unit == unit)))),
            ];

            IO<PrintResolution> Resolution(Workspace held)
                => print.Map(IO.pure).IfNone(() => RenderSettingsSource.Read(held.Document, static settings => IO.lift(() => PrintResolution.Of(settings))));

            IO<Unit> Taken(Workspace held, FrameRatio ratio)
                => (ratio, held.Now.Size) switch {
                    (FrameRatio.Paper { RenderSize: var sheet, Dpi: var dpi }, _) => Sized(held, sheet with { Print = held.Now.Print.Map(kept => kept with { PerInch = dpi }) || sheet.Print }),
                    (FrameRatio.Whole or FrameRatio.Proportion, RenderSize.Fixed current)
                        => Sized(held, current with { Pixels = FrameRatio.Extent(current.Pixels.Width, ratio.AspectAt(view)) }),
                    (FrameRatio.Crop, _) or (_, RenderSize.Viewport) => unitIO,
                } >> Workspace.Write(held.Document, draft => (held with { View = draft }).Tooled(Some<PictureTool>(this with { Ratio = ratio })).View);

            static string Named(UnitSystem unit) => Localization.UnitSystemName(unit, capitalize: true, singular: false, abbreviate: false);

            static IO<Unit> Sized(Workspace held, RenderSize size)
                => held.Now.Size == size ? unitIO : held.Chosen.Match(
                    Some: entry => ViewRows.Changed(held.Document, entry.Id, Wording.Write(LocalText.Culture, "Undo.View.Size", ("view", entry.Label), ("size", ViewSettings.Named(size))),
                        live => live with { Size = size }),
                    None: () => Workspace.Write(held.Document, view => view with { Size = Some(size) }));
        }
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
