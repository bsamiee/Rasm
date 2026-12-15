using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;

namespace Rasm.UI.Accessibility;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Accessible : Monoid<Accessible> {
    public static Accessible Derived { get; } = new();

    static Accessible Monoid<Accessible>.Empty => Derived;

    [SetsRequiredMembers]
    public Accessible() { }

    private Accessible(Unit _) { }

    public required Option<AccessRole> Role { get; init; }
    public required Option<string> Label { get; init; }
    public required Option<string> Help { get; init; }
    public required Option<Shortcut> Shortcut { get; init; }
    public required Option<AccessValue> Value { get; init; }
    public required Option<bool> Expanded { get; init; }
    public required Option<PhysicalAxis> Orientation { get; init; }
    public required Option<bool> Interrupts { get; init; }
    public required Option<ChartDescription> Chart { get; init; }

    public Accessible Combine(Accessible rhs)
        => new(unit) {
            Role = Role | rhs.Role,
            Label = Label | rhs.Label,
            Help = Help | rhs.Help,
            Shortcut = Shortcut | rhs.Shortcut,
            Value = Value | rhs.Value,
            Expanded = Expanded | rhs.Expanded,
            Orientation = Orientation | rhs.Orientation,
            Interrupts = Interrupts | rhs.Interrupts,
            Chart = Chart | rhs.Chart,
        };

    internal Option<string> Spoken(CultureInfo culture) => Joined(Seq(Label, Value.Map(value => value.Spoken(culture))).Somes());

    internal static Option<string> Joined(Seq<string> parts)
        => parts switch {
            { IsEmpty: true } => None,
            _ => Some(string.Join(' ', parts)),
        };
}
