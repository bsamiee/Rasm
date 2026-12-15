using System.Runtime.InteropServices;
using System.Text.Json.Serialization;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;

namespace Arches.Masonry;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<ArchReason>>]
internal sealed partial class Keystone : IDomains<Keystone> {
    public static Seq<DomainRule<Keystone>> Domains { get; } = [
        DomainRule.Of(static (Keystone stone) => stone.Width, static _ => new Scale(new Dimension.Number { Suffix = "×" }).Within(0.5, 2d) with { Curve = new ScaleCurve.Log() }),
        DomainRule.Of(static (Keystone stone) => stone.Projection, static _ => Scale.Length.Above(0d)),
    ];

    public double Width { get; }
    public double Projection { get; }

    public static Keystone Default { get; } = new(1d, 0d);

    public static Fin<Keystone> Validated(double width, double projection)
        => TryCreate(width, projection, out Keystone? keystone, out Fault<ArchReason>? fault) ? keystone : fault;

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref double width, ref double projection)
        => validationError = (width, projection) is ( > 0d and < double.PositiveInfinity, >= 0d and < double.PositiveInfinity)
            ? null
            : Fault.Of(ArchReason.KeystoneOutside, (width, projection));
}

[ComplexValueObject]
[ValidationError<Fault<ArchReason>>]
internal sealed partial class ArchBody : IDomains<ArchBody> {
    public static Seq<DomainRule<ArchBody>> Domains { get; } = [
        DomainRule.Of(static (ArchBody body) => body.Voussoirs, static body => Scale.Count.Within(1d, 99d) with { Step = body.Keystone.IsSome ? 2d : 1d, Origin = 1d }),
        DomainRule.Of(static (ArchBody body) => body.Ring, static _ => Scale.Length.Above(0d)),
        DomainRule.Of(static (ArchBody body) => body.Depth, static _ => Scale.Length),
    ];

    public double Ring { get; }
    public double Depth { get; }
    public int Voussoirs { get; }
    public Option<Keystone> Keystone { get; }

    [JsonIgnore]
    public Option<double> CrownRing => Keystone.Map(stone => Ring + stone.Projection).Filter(raised => raised > Ring);

    public static ArchBody Proportioned(double span, ArchProportions proportions) => new(span * proportions.Ring, span * proportions.Depth, proportions.Voussoirs, None);

    public static Fin<ArchBody> Validated(double ring, double depth, int voussoirs, Option<Keystone> keystone)
        => TryCreate(ring, depth, voussoirs, keystone, out ArchBody? body, out Fault<ArchReason>? fault) ? body : fault;

    static partial void ValidateFactoryArguments(ref Fault<ArchReason>? validationError, ref double ring, ref double depth, ref int voussoirs, ref Option<Keystone> keystone)
        => (validationError, voussoirs) = ((ring, depth, voussoirs) switch {
            (not (> 0d and < double.PositiveInfinity), _, _) => Fault.Of(ArchReason.RingOutside, ring),
            (_, 0d or not (> double.NegativeInfinity and < double.PositiveInfinity), _) => Fault.Of(ArchReason.DepthOutside, depth),
            (_, _, < 1) => Fault.Of(ArchReason.VoussoirsOutside, voussoirs),
            _ => null,
        }, keystone.IsSome ? voussoirs | 1 : voussoirs);
}

[Guid("5ef64d1f-8ef6-4ba9-bb9b-8063fbd3fbeb")]
internal sealed record ArchProportions(double Ring = 1d / 12d, double Depth = 1d / 4d, int Voussoirs = 13) : IDomains<ArchProportions> {
    public static Seq<DomainRule<ArchProportions>> Domains { get; } = [
        DomainRule.Of(static (ArchProportions proportions) => proportions.Ring, static _ => Scale.Percent.Above(Scale.Percent.Step)),
        DomainRule.Of(static (ArchProportions proportions) => proportions.Depth, static _ => Scale.Percent.Above(Scale.Percent.Step)),
        DomainRule.Of(static (ArchProportions proportions) => proportions.Voussoirs, static _ => Scale.Count.Above(1d)),
    ];

    public static Preference<ArchProportions> Stored { get; } = Preference.Of(
        IO.lift(static () => SettingsNode.Current).Bind(static node => Preference.Of(node, new Key.Named(nameof(ArchProportions)), new ArchProportions()).Read),
        static proportions => IO.lift(static () => SettingsNode.Current).Bind(node => Preference.Of(node, new Key.Named(nameof(ArchProportions)), new ArchProportions()).Write(proportions)));

    public static HostView.Page Page { get; } = new() {
        Identity = typeof(ArchProportions),
        Presentation = new Presentation(nameof(Arches)),
        Kind = PageDialog.Options,
        Children = [Group.Derived<ArchProportions>().In(static _ => Stored.State)],
    };
}
