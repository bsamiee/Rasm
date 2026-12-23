using Rasm.Drafting.Sheets;
using System.Globalization;
using System.Numerics;
using Darkroom.Queue.Planning;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rhino.UI;
using Rhino;

namespace Darkroom.Interface.Picture;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FrameControls {
    internal static Seq<Row<DarkroomState>> Rows(DarkroomState room, PictureTool.Frame frame, Snapshot<DarkroomState> state) {
        CultureInfo culture = state.Format.Culture;
        Seq<FrameRatio> ratios = [new FrameRatio.Whole(), new FrameRatio.Crop(), FrameRatio.ThreeTwo, FrameRatio.SixteenNine, FrameRatio.TwoOne, FrameRatio.Square];
        string safe = DarkroomWords.Write(culture, "Frame.Safe");
        RenderSize chosen = room.Now.Size;
        Option<(double Density, UnitSystem Unit)> print = chosen is RenderSize.Fixed fixedSize ? fixedSize.Print : None;
        bool metric = FrameRatio.RegionOf(culture).IsMetric;
        Seq<FrameRatio.Paper> papers = toSeq(SheetSize.Standard.Items.OrderBy(paper => paper.Convention == DraftingConvention.Iso != metric))
            .Bind(paper => toSeq(SheetOrientation.Items).Map(orientation => print.Match(
                Some: held => new FrameRatio.Paper(paper, orientation, held.Density),
                None: () => new FrameRatio.Paper(paper, orientation))));
        string Name(FrameRatio ratio)
            => ratio switch {
                FrameRatio.Whole => DarkroomWords.Write(culture, "Frame.Whole"),
                FrameRatio.Crop => DarkroomWords.Write(culture, "Frame.Crop"),
                FrameRatio.Proportion { Wide: 1, Tall: 1 } => DarkroomWords.Write(culture, "Frame.Square"),
                FrameRatio.Proportion { Wide: var wide, Tall: var tall } => DarkroomWords.Write(culture, "Frame.Ratio", ("wide", wide), ("tall", tall)),
                FrameRatio.Paper { Size.Name: var name, Orientation: var orientation } => DarkroomWords.Write(culture,
                    orientation == SheetOrientation.Portrait ? "Frame.Portrait" : "Frame.Landscape", ("sheet", name)),
            };
        System.Drawing.Size view = room.Picture.Frame.Map(static picture => picture.Camera.Pixels).IfNone(System.Drawing.Size.Empty);
        double aspect = frame.Ratio is FrameRatio.Crop
            ? room.View.Region.Filter(_ => view.Width > 0 && view.Height > 0).Map(rect => {
                Vector2 share = rect.High.Vector - rect.Low.Vector;
                return (double)view.Width * share.X / (view.Height * share.Y);
            }).Filter(static value => double.IsFinite(value) && value > 0d).IfNone(() => frame.Ratio.AspectAt(view))
            : frame.Ratio.AspectAt(view);
        IO<Unit> Choose(DarkroomState held, FrameRatio ratio)
            => (ratio, held.Now.Size) switch {
                (FrameRatio.Paper paper, RenderSize.Fixed current) when current.Print.IsSome
                    => Sized(held, paper.RenderSize with { Print = current.Print.Map(value => (paper.Dpi, value.Unit)) }, culture),
                (FrameRatio.Paper paper, _) => Sized(held, paper.RenderSize, culture),
                (FrameRatio.Crop, _) => unitIO,
                (_, RenderSize.Fixed current) => Sized(held, current with { Pixels = FrameRatio.Extent(current.Pixels.Width, ratio.AspectAt(view)) }, culture),
                (_, RenderSize.Viewport) => unitIO,
            }
                >> DarkroomState.Write(held.Document, draft => (held with { View = draft }).Tooled(Some<PictureTool>(frame with { Ratio = ratio })).View);
        Seq<Row<DarkroomState>> sizes = FrameRatio.Presets(aspect).Map<Row<DarkroomState>>(preset =>
            Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Frame.Width", ("width", preset.Pixels.Width)), held => Sized(held, preset with { Print = print }, culture)) with {
                Emphasis = chosen is RenderSize.Fixed current && current.Pixels == preset.Pixels ? Emphasis.Primary : Emphasis.Standard,
            });
        Seq<Row<DarkroomState>> sheets = papers.Map<Row<DarkroomState>>(paper => Row.Run<DarkroomState>(Name(paper), held => Choose(held, paper)) with {
            Emphasis = frame.Ratio == paper && chosen is RenderSize.Fixed output && output.Pixels == paper.Pixels ? Emphasis.Primary : Emphasis.Standard,
        });
        string size = chosen is RenderSize.Fixed selected
            ? DarkroomWords.Write(culture, "Frame.Width", ("width", selected.Pixels.Width))
            : DarkroomWords.Write(culture, "Frame.Size");
        string UnitName(UnitSystem unit) => Localization.UnitSystemName(unit, capitalize: true, singular: false, abbreviate: false);
        return [
            DarkroomPanes.Said(DarkroomWords.Write(culture, "Pill.Frame")),
            .. ratios.Map<Row<DarkroomState>>(ratio => Row.Run<DarkroomState>(Name(ratio), held => Choose(held, ratio)) with {
                Emphasis = ratio == frame.Ratio ? Emphasis.Primary : Emphasis.Standard,
            }),
            DarkroomPanes.MenuFor(new Key.Named(nameof(FrameRatio.Paper)), frame.Ratio is FrameRatio.Paper sheet ? Name(sheet) : DarkroomWords.Write(culture, "Frame.Paper"), sheets, state),
            DarkroomPanes.MenuFor(new Key.Named(nameof(RenderSize)), size, Seq<Row<DarkroomState>>(Row.Run<DarkroomState>(DarkroomWords.Write(culture, "Frame.ViewportSize"),
                held => Sized(held, new RenderSize.Viewport(), culture)) with {
                Emphasis = chosen is RenderSize.Viewport ? Emphasis.Primary : Emphasis.Standard,
            }) + sizes, state),
            .. chosen is RenderSize.Fixed fixedOutput ? Seq<Row<DarkroomState>>(Row.Run<DarkroomState>(
                print.Map(held => DarkroomWords.Write(culture, "Frame.DensityValue", ("density", held.Density)))
                    .IfNone(() => DarkroomWords.Write(culture, "Frame.Density")), held =>
                from defaults in RenderSettingsSource.Read(held.Document, static settings => IO.lift(() => (settings.ImageDpi, settings.ImageUnitSystem)))
                let density = print.IfNone(defaults)
                from changed in new ValueDialog<double>(LocalText.Of(DarkroomWords.Write(culture, "Frame.Density")),
                    new ValueKind<double>.Number(Scale.Free.Above(1d))) { Initial = Some(density.Density) }.Ask(Some(held.Document))
                from sized in frame.Ratio is FrameRatio.Paper paper ? Choose(held, paper with { Dpi = changed })
                    : Sized(held, fixedOutput with { Print = Some((changed, density.Unit)) }, culture)
                select unit),
                DarkroomPanes.MenuFor(new Key.Named(nameof(UnitSystem)), print.Map(value => UnitName(value.Unit)).IfNone(() => DarkroomWords.Write(culture, "Frame.PrintUnits")),
                    Seq(UnitSystem.Inches, UnitSystem.Centimeters).Map<Row<DarkroomState>>(unit =>
                        Row.Run<DarkroomState>(UnitName(unit), held =>
                            RenderSettingsSource.Read(held.Document, static settings => IO.lift(() => settings.ImageDpi))
                                .Bind(defaults => Sized(held, fixedOutput with { Print = Some((print.Map(static value => value.Density).IfNone(defaults), unit)) }, culture))) with {
                            Emphasis = print.Exists(value => value.Unit == unit) ? Emphasis.Primary : Emphasis.Standard,
                        }), state)) : [],
            Row.Change<DarkroomState>(safe, held => held.Tooled(Some<PictureTool>(frame with { SafeFrames = !frame.SafeFrames }))) with {
                Emphasis = frame.SafeFrames ? Emphasis.Primary : Emphasis.Standard,
            },
            DarkroomPanes.Done(culture),
        ];
    }

    private static IO<Unit> Sized(DarkroomState room, RenderSize size, CultureInfo culture)
        => unless(room.Now.Size == size, room.Chosen.Match(
            Some: entry => RenderQueue.Of(room.Document).Write(new Commit<RenderQueue>(
                DarkroomWords.Write(culture, "Undo.View.Size", ("view", entry.Label), ("size", size switch {
                    RenderSize.Fixed { Pixels: var pixels } => DarkroomWords.Write(culture, "Views.PixelSize", ("w", pixels.Width), ("h", pixels.Height)),
                    RenderSize.Viewport => DarkroomWords.Write(culture, "Frame.ViewportSize"),
                })),
                queue => queue.Entries.Find(live => live.Id == entry.Id).ToFin(Fault.Of(DarkroomReason.Missing, entry.Id))
                    .Map(live => queue.Replaced(live with { Size = size })))),
            None: () => DarkroomState.Write(room.Document, view => view with { Size = Some(size) }))).As();
}
