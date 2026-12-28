using MaterialStudio.Library;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.Skia;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record PhotoLots(Seq<PaletteColor> Found, Seq<PaletteColor> Lots) {
    private const double Widest = 3d;

    private Seq<PaletteColor> LeftOut => Found.Filter(color => !Lots.Exists(lot => lot.Oklab == color.Oklab)).Strict();

    private static PhotoLots Of(Seq<PaletteColor> found, double joints)
        => new(found, found.Count > 1
            ? toSeq(found.Filter(color => color.Share <= Widest * joints).OrderBy(static color => double.Hypot(color.Oklab.Y, color.Oklab.Z))).Head
                .Map(mortar => found.Filter(color => color.Oklab != mortar.Oklab).Strict()).IfNone(found) : found);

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
            Help = "The grayest color that covers no more than joints can is taken for the mortar.",
        },
        Row.Change<PhotoLots>("Use Every Color", static held => held with { Lots = held.Found }) with { Shown = static held => !held.LeftOut.IsEmpty });

    internal static IO<Unit> Ask(StudioState state, Blend blend)
        => (from region in state.Bench.Gallery.Photo
            from photo in state.Gallery.Photo.Filter(photo => photo.File == region.File)
            select photo.Look(region)).Match(
            Some: look => IO.lift(look).Bind(seen => StudioPanel.Interface.Ask(state.Document,
                new Question<PhotoLots>("Lots from the photo", Of(seen.Palette.Joined().Colors, blend.Joints(state)), Rows) { Accept = "Make These Lots" },
                chosen => StudioState.Read(state.Document).Bind(now => IO.lift(blend.Matched(now, "Lots From a Photo", chosen.Lots.Map(static color => (color.Color, (double)color.Share)), alone: true)).Bind(identity)))),
            None: () => StockDialog.File("Photo of the Bricks", new FileRules(FileChoice.Open), state.Document).Bind(file => MaterialGallery.Looking(state, file)));
}
