using System.ComponentModel;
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
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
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

[Description("What a person has open over a viewport, one at a time")]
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
                .. workspace.Picture.Viewer.Map(viewer => Row.Run<Workspace>(Wording.Write(culture, "Pill.Model"), held =>
                    ViewportComparison.CurrentOf(held.Document, viewer.Viewport).Bind(current => held.Write(live =>
                        Adjusted(live, active => active with { Against = new CompareSide.Model(current.Mode.Id, viewer.Viewport) }))))
                    .Chosen(Against is CompareSide.Model)).ToSeq(),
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

    [Description("Light in stops, with the cell of a waveform a person points at in the picture or in the scope")]
    internal sealed record Stops(Option<WaveformCell> Cell = default) : PictureTool;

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
                        .Chosen(Ratio == sheet && chosen.Pixels == Some(sheet.Pixels)))),
                Overlays.Folded(nameof(RenderSize), chosen.Pixels.Map(Width).IfNone(() => Wording.Write(culture, "Frame.Size")), [
                    Row.Run<Workspace>(Wording.Write(culture, "Frame.ViewportSize"), static held => Sized(held, new RenderSize())).Chosen(chosen.Pixels.IsNone),
                    .. FrameRatio.Presets(aspect).Choose(preset => preset.Pixels.Map(pixels => Row.Run<Workspace>(Width(pixels), held => Sized(held, preset with { Print = print }))
                        .Chosen(chosen.Pixels == Some(pixels)))),
                ]),
                .. chosen.Pixels.IsSome ? Printed(chosen) : [],
                Row.Change<Workspace>(Wording.Write(culture, "Frame.Safe"), held => held.Tooled(Some<PictureTool>(this with { SafeFrames = !SafeFrames }))).Chosen(SafeFrames),
                Overlays.Done(culture),
            ];

            string Width(Size pixels) => Wording.Write(culture, "Frame.Width", ("width", pixels.Width));

            Seq<Row<Workspace>> Printed(RenderSize size) => [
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
                => (ratio, held.Now.Size.Pixels) switch {
                    (FrameRatio.Paper { RenderSize: var sheet, Dpi: var dpi }, _) => Sized(held, sheet with { Print = held.Now.Print.Map(kept => kept with { PerInch = dpi }) || sheet.Print }),
                    (FrameRatio.Whole or FrameRatio.Proportion, var pixels) => pixels.Traverse(size =>
                        Sized(held, held.Now.Size with { Pixels = FrameRatio.Extent(size.Width, ratio.AspectAt(view)) })).As().Map(static _ => unit),
                    (FrameRatio.Crop, _) => unitIO,
                } >> held.Write(live => live.Tooled(Some<PictureTool>(this with { Ratio = ratio })));

            static string Named(UnitSystem unit) => Localization.UnitSystemName(unit, capitalize: true, singular: false, abbreviate: false);

            static IO<Unit> Sized(Workspace held, RenderSize size)
                => held.Now.Size == size ? unitIO : held.Chosen.Match(
                    Some: entry => ViewRows.Changed(held.Document, entry.Id, Wording.Write(LocalText.Culture, "Undo.View.Size", ("view", entry.Label), ("size", ViewSettings.Named(size))),
                        live => live with { Size = size }),
                    None: () => Workspace.Write(held.Document, view => view with { Size = Some(size) }));
        }
    }

    internal sealed record Part(Guid Effect, CoverageSource By) : PictureTool {
        internal int Occurrence { get; init; }
    }
    internal sealed record Vary(Guid Effect, Key Setting) : PictureTool;
    internal sealed record HuePick(Guid Effect) : PictureTool;
    internal sealed record Changes : PictureTool;
    internal sealed record Layers : PictureTool {
        public HashSet<Key> Hidden { get; init; }
        public Option<RenderChannel> Channel { get; init; }
    }

    [Description("Styles of the viewport beside each other, or one of them while it is edited")]
    internal sealed record Styles(ViewportComparison Comparison) : PictureTool;

    [Description("Every view beside the others. A look taken from the strip goes to the target, or without one to the document")]
    internal sealed record Sheet(Option<Guid> Target = default) : PictureTool;

    [Description("Prints of a run a person opened again. Those of a run that just ended show without it")]
    internal sealed record Results : PictureTool;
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
