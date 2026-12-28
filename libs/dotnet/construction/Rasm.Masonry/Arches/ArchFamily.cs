using System.ComponentModel.DataAnnotations;
using System.Reflection;

namespace Rasm.Masonry.Arches;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class ArchFamily {
    public static readonly ArchFamily Circular = new(nameof(Circular)) { Joined = true };
    public static readonly ArchFamily Horseshoe = new(nameof(Horseshoe));
    public static readonly ArchFamily Gothic = new(nameof(Gothic)) { Joined = true };
    public static readonly ArchFamily Ogee = new(nameof(Ogee));
    [Display(Name = "Three-Centered")]
    public static readonly ArchFamily ThreeCentered = new(nameof(ThreeCentered));
    [Display(Name = "Four-Centered")]
    public static readonly ArchFamily FourCentered = new(nameof(FourCentered));
    public static readonly ArchFamily Multifoil = new(nameof(Multifoil));
    public static readonly ArchFamily Catenary = new(nameof(Catenary));
    public static readonly ArchFamily Flat = new(nameof(Flat)) { Joined = true };

    [IgnoreMember]
    private bool Joined { get; init; }

    private static readonly Lazy<FrozenDictionary<ArchFamily, (Seq<ArchType> Types, Option<RiseRange> Range)>> s_catalog =
        new(static () => ArchType.Items.GroupBy(static type => type.Family).ToFrozenDictionary(
            static family => family.Key,
            static family => {
                Seq<ArchType> types = toSeq(family).Strict();
                Seq<RiseRange> ranges = types.Choose(static type => type.Rises).Strict();
                Option<RiseRange> range = family.Key.Joined
                    ? Some(new RiseRange(ranges.Map(static held => held.Low).MinBy(static limit => limit.Rise), ranges.Map(static held => held.High).MaxBy(static limit => limit.Rise)) {
                        Proportions = toSeq(ranges.Bind(static held => held.Proportions).Distinct().OrderBy(static mark => mark.Rise)).Strict(),
                    })
                    : None;
                return (types, range);
            }));

    public string Title => typeof(ArchFamily).GetField(Key)?.GetCustomAttribute<DisplayAttribute>()?.GetName() ?? Key;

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
    public Option<RiseRange> Range => s_catalog.Value[this].Range;
}
