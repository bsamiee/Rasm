using System.ComponentModel.DataAnnotations;

namespace Rasm.Masonry.Arches;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
public sealed partial class ArchCrown {
    [Display(Name = "Round")]
    public static readonly ArchCrown Rounded = new(nameof(Rounded), 0d, double.Pi / 2d);
    public static readonly ArchCrown Pointed = new(nameof(Pointed), 0.5, double.Pi / 3d);

    internal double Center { get; }
    internal double Sweep { get; }
}
