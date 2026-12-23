using System.ComponentModel.DataAnnotations;

namespace Arches.Modeling.Profiles;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
internal sealed partial class ArchCrown {
    [Display(Name = "Round")]
    public static readonly ArchCrown Rounded = new(nameof(Rounded), 0d, double.Pi / 2d);
    public static readonly ArchCrown Pointed = new(nameof(Pointed), 0.5, double.Pi / 3d);

    public double Center { get; }
    public double Sweep { get; }
}
