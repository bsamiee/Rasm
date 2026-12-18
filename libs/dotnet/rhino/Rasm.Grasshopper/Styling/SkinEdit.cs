using Eto.Drawing;
using Grasshopper2.Types.Colour;
using Grasshopper2.UI.Skinning;
using Rasm.Grasshopper.Types;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Wacton.Unicolour;

namespace Rasm.Grasshopper.Styling;

public readonly union SkinColour(Unicolour, Color, Colour) {
    public Colour ToColour()
        => this switch {
            Unicolour value => HostValues.ToColour(value),
            Color value => Colour.FromEto(value),
            Colour value => value,
        };
}

public closed record SkinEdit(PropertyId Property) {
    public sealed record Set(PropertyId Property, Binding Binding) : SkinEdit(Property);

    public sealed record Clear(PropertyId Property) : SkinEdit(Property);

    public sealed record Freeze(PropertyId Property) : SkinEdit(Property);

    public static SkinEdit Colour(PropertyId property, SkinColour value) => new Set(property, Binding.Literal(SkinValue.From(value.ToColour())));

    public static SkinEdit Number(PropertyId property, double value) => new Set(property, Binding.Literal(SkinValue.From(value)));

    public static SkinEdit Filter(PropertyId property, params ReadOnlySpan<Modifier> modifiers) => new Set(property, Binding.Literal(SkinValue.From(modifiers.ToArray())));

    public static SkinEdit Dash(PropertyId property, params ReadOnlySpan<float> lengths) => new Set(property, Binding.Literal(SkinValue.From(lengths.ToArray())));

    public static SkinEdit Inherit(PropertyId property, PropertyId source, params ReadOnlySpan<Modifier> modifiers) => new Set(property, Binding.Inherit(source, modifiers.ToArray()));

    public SkinEdit InMode(PropertyId mode) {
        PropertyId origin = SkinProperties.Mode(Property);
        PropertyId Retarget(PropertyId id) => SkinProperties.Mode(id) == origin ? SkinProperties.WithMode(id, mode) : id;
        ColourOperand RetargetOperand(ColourOperand operand) => operand.IsReference ? ColourOperand.Reference(Retarget(operand.Property)) : operand;
        Modifier RetargetModifier(Modifier modifier)
            => modifier switch {
                Modifier.Mix mix => new Modifier.Mix(RetargetOperand(mix.Operand), mix.Percent),
                Modifier.CopyHue copyHue => new Modifier.CopyHue(RetargetOperand(copyHue.Operand)),
                _ => modifier,
            };

        return this switch {
            Set { Binding: { IsInherited: true } binding } set =>
                new Set(Retarget(set.Property), Binding.Inherit(Retarget(binding.Source), [.. binding.Modifiers.Select(RetargetModifier)])),
            Set { Binding: { Kind: PropertyType.Filter } binding } set =>
                new Set(Retarget(set.Property), Binding.Literal(SkinValue.From([.. (binding.Value.Filter ?? []).Select(RetargetModifier)]))),
            Set set => new Set(Retarget(set.Property), set.Binding),
            Clear clear => new Clear(Retarget(clear.Property)),
            Freeze freeze => new Freeze(Retarget(freeze.Property)),
        };
    }

    public static Fin<SkinDefinition> Parse(string text)
        => Try.lift(() => (Skin: SkinDefinition.Parse(text, out string[] diagnostics), Diagnostics: diagnostics))
            .Run()
            .MapFail(error => Fault.Of(RhinoReason.Invalid, text, inner: error))
            .Bind(static parsed => parsed.Diagnostics.Length is 0
                ? FinSucc(parsed.Skin)
                : Fault.Of(RhinoReason.Invalid, toSeq(parsed.Diagnostics)));

    public static Fin<SkinDefinition> Standard(string name)
        => Conversions.Required(SkinServer.StandardText(name), subject: name).Bind(Parse);

    public static Fin<SkinDefinition> Apply(SkinDefinition basis, Seq<SkinEdit> edits)
        => edits.Traverse(static edit => Fault.Unless(SkinProperties.IsValid(edit.Property), RhinoReason.Invalid, edit.Property)).As()
            .Bind(_ => {
                SkinDefinition result = basis.Duplicate();
                (Seq<SkinEdit> tail, Seq<Func<SkinDefinition, Fin<SkinDefinition>>> steps) = edits.Fold(
                    (Pending: Seq<SkinEdit>(), Steps: Seq<Func<SkinDefinition, Fin<SkinDefinition>>>()),
                    static (state, edit) => edit switch {
                        Freeze freeze => (
                            [],
                            state.Steps.Add(skin => ApplyBatch(skin, state.Pending).Bind(held => Try.lift(() => {
                                held.Freeze(freeze.Property);
                                return held;
                            }).Run().MapFail(error => Fault.Of(RhinoReason.Invalid, SkinProperties.ToToken(freeze.Property), inner: error))))),
                        Set or Clear => (state.Pending.Add(edit), state.Steps),
                    });
                return steps.Add(skin => ApplyBatch(skin, tail)).FoldM(result, static (skin, step) => step(skin)).As();
            });

    public static Seq<SkinEdit> Diff(SkinDefinition basis, SkinDefinition target)
        => toSeq(SkinProperties.All).Choose(id => (basis[id], target[id]) switch {
            (null, null) => Option<SkinEdit>.None,
            (not null, null) => Some<SkinEdit>(new Clear(id)),
            (null, { } next) => Some<SkinEdit>(new Set(id, next)),
            ( { } prior, { } next) when !string.Equals(prior.ToText(), next.ToText(), StringComparison.Ordinal) => Some<SkinEdit>(new Set(id, next)),
            _ => None,
        }).Strict();

    public static Seq<SkinEdit> Recolour(SkinDefinition basis, Func<Unicolour, Unicolour> transform, Func<PropertyId, bool>? include = null)
        => toSeq(basis.BoundProperties).Choose(id => (include?.Invoke(id) ?? true, basis[id]) switch {
            (true, { IsInherited: false, Kind: PropertyType.Colour } binding) =>
                Some(Colour(id, transform(HostValues.ToUnicolour(binding.Value.Colour)))),
            _ => None,
        }).Strict();

    private static Fin<SkinDefinition> ApplyBatch(SkinDefinition result, Seq<SkinEdit> batch) {
        Seq<SkinEdit> effective = toSeq(batch.GroupBy(static edit => edit.Property).Select(static group => group.Last())).Strict();
        return effective.IsEmpty
            ? FinSucc(result)
            : Try.lift(() => effective.Iter(edit => ignore(result.Unbind(edit.Property)))).Run()
                .Bind(_ => effective.Choose(static edit => edit switch {
                    Set set => Some(set),
                    Clear or Freeze => None,
                }).FoldM(unit, (_, set) => Try.lift(() => {
                    result.Bind(set.Property, set.Binding);
                    return unit;
                }).Run().MapFail(error => Fault.Of(RhinoReason.Invalid, SkinProperties.ToToken(set.Property), inner: error))).As())
                .Map(_ => result);
    }
}

public sealed record TintedSkin(Unicolour Neutral, Unicolour Accent) {
    public Seq<SkinEdit> Apply(SkinDefinition basis)
        => SkinEdit.Recolour(basis, new ColorModifier.Tint(Neutral, Accent).Of, static id =>
            SkinProperties.Family(id) is not (PropertyId.Messaging or PropertyId.Icons)
            && !SkinProperties.Variant(id).HasFlag(PropertyId.Tentative));
}
