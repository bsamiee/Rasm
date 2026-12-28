using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.RhinoCommon.Documents;
using Rasm.Storage.Files;
using Wacton.Unicolour;

namespace MaterialStudio.Library;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record MaterialQuery {
    internal static MaterialQuery Everything { get; } = new();

    public Option<PhotoRegion> Photo { get; init; }
    public Option<Appearance> Seen { get; init; }
    public Option<Palette> Colors { get; init; }
    public AppearanceSearch Likeness { get; init; } = AppearanceSearch.Default;

    internal bool IsVisual => Photo.IsSome || Colors.IsSome;

    internal Fin<Option<Appearance>> Look(Option<Photo> opened)
        => Photo.Traverse(region => opened.Filter(photo => photo.File == region.File).Map(photo => photo.Look(region))
                .IfNone(() => Seen.ToFin(Fault.Of(RhinoReason.Missing, region.File)))).As()
            .Map(seen => seen.Map(look => Colors.Map(colors => look with { Palette = colors }).IfNone(look)) || Colors.Map(Appearance.Of));

    // --- [CHOICES]

    internal MaterialQuery By(Option<FilePath> photo) => this with { Photo = photo.Map(static file => new PhotoRegion(file)), Seen = None };

    internal Fin<MaterialQuery> With(Palette colors) => With(Colors.ToSeq().Bind(static held => held.Colors) + colors.Colors);

    internal Fin<MaterialQuery> With(Seq<PaletteColor> mix)
        => mix.IsEmpty switch {
            true => this with { Colors = None },
            false => Palette.Of(mix.Map(static color => (color.Color, (double)color.Share))).Map(palette => this with { Colors = Some(palette) }),
        };
}
