using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Painting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Glass(
    Unicolour Color,
    [property: Description("Share of its color the glass returns as a mirror does, 1 for gold leaf")][property: Range(0d, 1d)] float Mirror = 0f);

public sealed partial record Mosaic : IEffect<Mosaic> {
    [Description("Time that breaks and sets the pieces anew")]
    public EffectClock Clock { get; init; } = EffectClock.Default with { Pace = 0f, Hold = Hold.MinValue };

    [Description("Glasses on hand, of which every piece takes the nearest. Without any it keeps the color of the picture")]
    public Seq<Glass> Glasses { get; init; }

    [Description("Glasses of the rows beside a contour, from the contour outward")]
    public Seq<Glass> Borders { get; init; }

    [Description("Rendered plane that shows where tesserae shrink")]
    public Option<PlaneRole> DetailPlane { get; init; }

    public EffectNeeds Needs => Clock.Reseeding with { Guides = DetailPlane.ToSeq() };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        return from detail in DetailPlane.Traverse(context.Required).As()
               from glasses in Table(Glasses)
               from borders in Table(Borders)
               let draw = Clock.At(context).Period
               select Some(context.Replacement(new Tiling.Laid(input, this, context.Seeded(Cuts.Seed, draw), context.Seeded(Setting.Seed, draw), context.Working) {
                   Detail = detail, Glasses = glasses, Borders = borders,
               }));

        Fin<Option<Picture>> Table(Seq<Glass> held)
            => held.IsEmpty
                ? Option<Picture>.None
                : Picture.Table([.. held.Map(glass => context.Working.Linear(glass.Color) with { W = glass.Mirror })]).Map(Some);
    }
}
