using System.ComponentModel.DataAnnotations;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Interfaces;

namespace Arches.Modeling.Profiles;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class ArchFamily {
    public static readonly ArchFamily Circular = new(nameof(Circular), 0) { Joined = true };
    public static readonly ArchFamily Horseshoe = new(nameof(Horseshoe), 0);
    public static readonly ArchFamily Gothic = new(nameof(Gothic), 1) { Joined = true };
    public static readonly ArchFamily Ogee = new(nameof(Ogee), 1);
    [Display(Name = "Three-Centered")]
    public static readonly ArchFamily ThreeCentered = new(nameof(ThreeCentered), 2);
    [Display(Name = "Four-Centered")]
    public static readonly ArchFamily FourCentered = new(nameof(FourCentered), 2);
    public static readonly ArchFamily Multifoil = new(nameof(Multifoil), 3);
    public static readonly ArchFamily Catenary = new(nameof(Catenary), 3);
    public static readonly ArchFamily Flat = new(nameof(Flat), 3) { Joined = true };

    public int Group { get; }
    [IgnoreMember]
    private bool Joined { get; init; }

    private static readonly Lazy<FrozenDictionary<ArchFamily, (Seq<ArchType> Types, Option<Scale> Range)>> s_catalog =
        new(static () => ArchType.Items.GroupBy(static type => type.Family).ToFrozenDictionary(
            static family => family.Key,
            static family => {
                Seq<ArchType> types = toSeq(family).Strict();
                Seq<Scale> scales = types.Choose(static type => type.Rises).Strict();
                Option<Scale> range = family.Key.Joined
                    ? Some(Scale.Length.Within(scales.Map(static scale => scale.Low).MinBy(static limit => limit.At),
                        scales.Map(static scale => scale.High).MaxBy(static limit => limit.At)) with {
                        Signed = true,
                        Landmarks = toSeq(scales.Bind(static scale => scale.Landmarks).Distinct().OrderBy(static mark => mark.At)).Strict(),
                    })
                    : None;
                return (types, range);
            }));

    public string Title => Item.Named(unit, this).Name;

    [IgnoreMember]
    public Seq<ArchType> Types => s_catalog.Value[this].Types;

    public string Forms {
        get {
            Seq<string> forms = Types.Map(static type => type.Form);
            return forms switch {
                [var first] => first,
                [var first, var second] => $"{first} or {second}",
                _ => $"{string.Join(", ", forms.Init)}, or {forms[^1]}",
            };
        }
    }

    [IgnoreMember]
    public Option<Scale> Range => s_catalog.Value[this].Range;
}
