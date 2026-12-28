using System.Globalization;
using System.Numerics;
using Darkroom.Queue.Planning;
using Rasm.Drafting.Sheets;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rhino;
using Rhino.UI;

namespace Darkroom.Pictures;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FrameControls {
    internal static Seq<Row<Workspace>> Rows(Workspace workspace, PictureTool.Frame frame, CultureInfo culture) {
        Seq<FrameRatio> ratios = [new FrameRatio.Whole(), new FrameRatio.Crop(), FrameRatio.ThreeTwo, FrameRatio.SixteenNine, FrameRatio.TwoOne, FrameRatio.Square];
        string safe = Wording.Write(culture, "Frame.Safe");
        RenderSize chosen = workspace.Now.Size;
        Option<PrintResolution> print = workspace.Now.Print;
        bool metric = FrameRatio.RegionOf(culture).IsMetric;
        Seq<FrameRatio.Paper> papers = toSeq(SheetSize.Standard.Items.OrderBy(paper => paper.Convention == DraftingConvention.Iso != metric))
            .Bind(paper => toSeq(SheetOrientation.Items).Map(orientation => print.Match(
                Some: held => new FrameRatio.Paper(paper, orientation, held.PerInch),
                None: () => new FrameRatio.Paper(paper, orientation))));
        string Name(FrameRatio ratio)
            => ratio switch {
                FrameRatio.Whole => Wording.Write(culture, "Frame.Whole"),
                FrameRatio.Crop => Wording.Write(culture, "Frame.Crop"),
                FrameRatio.Proportion { Wide: 1, Tall: 1 } => Wording.Write(culture, "Frame.Square"),
                FrameRatio.Proportion { Wide: var wide, Tall: var tall } => Wording.Write(culture, "Frame.Ratio", ("wide", wide), ("tall", tall)),
                FrameRatio.Paper { Size.Name: var name, Orientation: var orientation } => Wording.Write(culture,
                    orientation == SheetOrientation.Portrait ? "Frame.Portrait" : "Frame.Landscape", ("sheet", name)),
            };
        System.Drawing.Size view = workspace.Picture.Frame.Map(static picture => picture.Camera.Pixels).IfNone(System.Drawing.Size.Empty);
        double aspect = frame.Ratio is FrameRatio.Crop
            ? workspace.View.Region.Filter(_ => view.Width > 0 && view.Height > 0).Map(rect => {
                Vector2 share = rect.High.Vector - rect.Low.Vector;
                return (double)view.Width * share.X / (view.Height * share.Y);
            }).Filter(static value => double.IsFinite(value) && value > 0d).IfNone(() => frame.Ratio.AspectAt(view))
            : frame.Ratio.AspectAt(view);
        IO<Unit> Choose(Workspace held, FrameRatio ratio)
            => (ratio, held.Now.Size) switch {
                (FrameRatio.Paper paper, RenderSize.Fixed current) when current.Print.IsSome
                    => Sized(held, paper.RenderSize with { Print = current.Print.Map(value => value with { PerInch = paper.Dpi }) }, culture),
                (FrameRatio.Paper paper, _) => Sized(held, paper.RenderSize, culture),
                (FrameRatio.Crop, _) => unitIO,
                (_, RenderSize.Fixed current) => Sized(held, current with { Pixels = FrameRatio.Extent(current.Pixels.Width, ratio.AspectAt(view)) }, culture),
                (_, RenderSize.Viewport) => unitIO,
            }
                >> Workspace.Write(held.Document, draft => (held with { View = draft }).Tooled(Some<PictureTool>(frame with { Ratio = ratio })).View);
        Seq<Row<Workspace>> sizes = FrameRatio.Presets(aspect).Map<Row<Workspace>>(preset =>
            Row.Run<Workspace>(Wording.Write(culture, "Frame.Width", ("width", preset.Pixels.Width)), held => Sized(held, preset with { Print = print }, culture)) with {
                Emphasis = chosen is RenderSize.Fixed current && current.Pixels == preset.Pixels ? Emphasis.Primary : Emphasis.Standard,
            });
        Seq<Row<Workspace>> sheets = papers.Map<Row<Workspace>>(paper => Row.Run<Workspace>(Name(paper), held => Choose(held, paper)) with {
            Emphasis = frame.Ratio == paper && chosen is RenderSize.Fixed output && output.Pixels == paper.Pixels ? Emphasis.Primary : Emphasis.Standard,
        });
        string UnitName(UnitSystem unit) => Localization.UnitSystemName(unit, capitalize: true, singular: false, abbreviate: false);
        return [
            Overlays.Said(Wording.Write(culture, "Pill.Frame")),
            .. ratios.Map<Row<Workspace>>(ratio => Row.Run<Workspace>(Name(ratio), held => Choose(held, ratio)) with {
                Emphasis = ratio == frame.Ratio ? Emphasis.Primary : Emphasis.Standard,
            }),
            new Group<Workspace>(sheets) {
                Key = new Key.Named(nameof(FrameRatio.Paper)),
                Name = frame.Ratio is FrameRatio.Paper sheet ? Name(sheet) : Wording.Write(culture, "Frame.Paper"),
                Folded = true,
            },
            new Group<Workspace>([
                Row.Run<Workspace>(Wording.Write(culture, "Frame.ViewportSize"), held => Sized(held, new RenderSize.Viewport(), culture)) with {
                    Emphasis = chosen is RenderSize.Viewport ? Emphasis.Primary : Emphasis.Standard,
                },
                .. sizes,
            ]) {
                Key = new Key.Named(nameof(RenderSize)),
                Name = chosen is RenderSize.Fixed selected
                    ? Wording.Write(culture, "Frame.Width", ("width", selected.Pixels.Width)) : Wording.Write(culture, "Frame.Size"),
                Folded = true,
            },
            .. chosen is RenderSize.Fixed fixedOutput ? Seq<Row<Workspace>>(Row.Run<Workspace>(
                print.Map(held => Wording.Write(culture, "Frame.DensityValue", ("density", held.PerInch)))
                    .IfNone(() => Wording.Write(culture, "Frame.Density")), held =>
                from defaults in RenderSettingsSource.Read(held.Document, static settings => IO.lift(() => PrintResolution.Of(settings)))
                let density = print.IfNone(defaults)
                from changed in new ValueDialog<double>(LocalText.Of(Wording.Write(culture, "Frame.Density")),
                    new ValueKind<double>.Number(Scale.Free.Above(1d))) { Initial = Some(density.PerInch) }.Ask(Some(held.Document))
                from sized in frame.Ratio is FrameRatio.Paper paper ? Choose(held, paper with { Dpi = changed })
                    : Sized(held, fixedOutput with { Print = Some(density with { PerInch = changed }) }, culture)
                select unit),
                new Group<Workspace>(Seq(UnitSystem.Inches, UnitSystem.Centimeters).Map<Row<Workspace>>(unit =>
                    Row.Run<Workspace>(UnitName(unit), held =>
                        RenderSettingsSource.Read(held.Document, static settings => IO.lift(() => PrintResolution.Of(settings)))
                            .Bind(defaults => Sized(held, fixedOutput with { Print = Some(print.IfNone(defaults) with { Unit = unit }) }, culture))) with {
                        Emphasis = print.Exists(value => value.Unit == unit) ? Emphasis.Primary : Emphasis.Standard,
                    })) {
                    Key = new Key.Named(nameof(UnitSystem)),
                    Name = print.Map(value => UnitName(value.Unit)).IfNone(() => Wording.Write(culture, "Frame.PrintUnits")),
                    Folded = true,
                }) : [],
            Row.Change<Workspace>(safe, held => held.Tooled(Some<PictureTool>(frame with { SafeFrames = !frame.SafeFrames }))) with {
                Emphasis = frame.SafeFrames ? Emphasis.Primary : Emphasis.Standard,
            },
            Overlays.Done(culture),
        ];
    }

    private static IO<Unit> Sized(Workspace workspace, RenderSize size, CultureInfo culture)
        => unless(workspace.Now.Size == size, workspace.Chosen.Match(
            Some: entry => RenderQueue.Of(workspace.Document).Write(new Commit<RenderQueue>(
                Wording.Write(culture, "Undo.View.Size", ("view", entry.Label), ("size", size switch {
                    RenderSize.Fixed { Pixels: var pixels } => Wording.Write(culture, "Views.PixelSize", ("w", pixels.Width), ("h", pixels.Height)),
                    RenderSize.Viewport => Wording.Write(culture, "Frame.ViewportSize"),
                })),
                queue => queue.Entries.Find(live => live.Id == entry.Id).ToFin(Fault.Of(FinishingReason.Missing, entry.Id))
                    .Map(live => queue.Replaced(live with { Size = size })))),
            None: () => Workspace.Write(workspace.Document, view => view with { Size = Some(size) }))).As();
}
