using MaterialStudio.Library;
using MaterialStudio.Repairs;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Skia;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;
using Wacton.Unicolour;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record PhotoLots(Seq<PaletteColor> Found, Seq<PaletteColor> Lots) {
    private const double Widest = 3d;

    public Option<WallMatch> Wall { get; init; }

    private Seq<PaletteColor> LeftOut => Found.Filter(color => !Lots.Exists(lot => lot.Oklab == color.Oklab)).Strict();

    private static PhotoLots Of(Seq<PaletteColor> found, double joints, Option<WallMatch> wall)
        => new(found, found.Count > 1
            ? toSeq(found.Filter(color => color.Share <= Widest * joints).OrderBy(color => wall.Map(match => color.Color.Difference(match.Mortar, DeltaE.Ok)).IfNone(() => double.Hypot(color.Oklab.Y, color.Oklab.Z)))).Head
                .Map(mortar => found.Filter(color => color.Oklab != mortar.Oklab).Strict()).IfNone(found) : found) { Wall = wall };

    private static Group<PhotoLots> Rows { get; } = new(
        Row.Of<PhotoLots, Seq<PaletteColor>>("Bricks", static held => Some(held.Lots),
            static (held, mix) => Fault.Unless(!mix.IsEmpty, RhinoReason.Missing, nameof(Lots)).Map(_ => held with { Lots = mix })).Drawn(static bound => MaterialGallery.Swatches(bound, weighed: true)) with {
            Help = "Each becomes a lot with this share, of the nearest clay fired to its color. Leave out what is not a brick.",
        },
        Row.Show<PhotoLots>("Left out", static held => new View.Flex(PhysicalAxis.Horizontal, held.LeftOut.Map(static color => (View)(ColorPicker.Patch(color.Color) with {
            Width = new Sizing.Fixed(new StyleLength { Controls = 0.6f }),
            Height = new Sizing.Fixed(new StyleLength { Controls = 0.6f }),
        }))) { Wraps = true, Gap = Gap.Row }) with {
            Shown = static held => !held.LeftOut.IsEmpty,
            Help = "The mortar color comes from the bed joints where visible. Otherwise the grayest likely joint color is left out.",
        },
        Row.Change<PhotoLots>("Use Every Color", static held => held with { Lots = held.Found }) with { Shown = static held => !held.LeftOut.IsEmpty });

    internal static IO<Unit> Ask(StudioState state, Blend blend)
        => (from region in state.Bench.Gallery.Photo
            from photo in state.Gallery.Photo.Filter(photo => photo.File == region.File)
            select IO.lift(() => from seen in photo.Look(region)
                                 from wall in WallMatch.Read(photo, region, seen, state.Finish.Map(static finish => RepairEvent.Present(finish.Design)).Filter(static years => years > 0d).IfNone((double)state.Bench.Delivery.Oldest))
                                 select Of(seen.Palette.Joined().Colors, blend.Joints(state), wall))).Match(
            Some: read => read.OffMainThread.Bind(lots => StudioPanel.Interface.Ask(state.Document,
                new Question<PhotoLots>("Lots from the photo", lots, Rows, lots.Wall.IsSome
                    ? WallMatch.Rows(blend).Under<PhotoLots>(static held => held.Wall, static (held, wall) => held with { Wall = Some(wall) })
                    : new Group<PhotoLots>(Row.Show<PhotoLots>("Wall dimensions", static _ => new View.Text("For a repair match, mark a known length and include several complete courses and upright joints.") { Role = TypeRole.Note }))) { Accept = lots.Wall.IsSome ? "Match the Wall" : "Make These Lots" },
                chosen => blend.Matched(state, "Lots From a Photo", chosen.Lots.Map(static color => (color.Color, (double)color.Share)), alone: true, wall: chosen.Wall))),
            None: () => StockDialog.File("Photo of the Bricks", new FileRules(FileChoice.Open), state.Document).Bind(file => MaterialGallery.Looking(state, file)));
}
