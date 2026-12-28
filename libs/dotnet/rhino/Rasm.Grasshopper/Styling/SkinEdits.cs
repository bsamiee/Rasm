using Grasshopper2.UI.Skinning;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Settings;
using Wacton.Unicolour;

namespace Rasm.Grasshopper.Styling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SkinEdits {
    extension(SkinDefinition skin) {
        public void Set(PropertyId property, Unicolour color) => skin.Set(property, HostValues.ToColour(color));

        public Unit Recolour(Func<Unicolour, Unicolour> change, Func<PropertyId, bool>? include = null)
            => toSeq(skin.BoundProperties).Filter(id => include?.Invoke(id) ?? true)
                .Choose(id => skin[id] is { IsInherited: false, Kind: PropertyType.Colour } binding
                    ? Some((Property: id, Color: change(HostValues.ToUnicolour(binding.Value.Colour)))) : None)
                .Strict().Iter(row => skin.Set(row.Property, row.Color));

        public Unit Tint(Unicolour neutral, Unicolour accent)
            => skin.Recolour(new ColorModifier.Tint(neutral, accent).Of, static id =>
                SkinProperties.Family(id) is not (PropertyId.Messaging or PropertyId.Icons)
                && !SkinProperties.Variant(id).HasFlag(PropertyId.Tentative));

        public Unit CopyMode(PropertyId from, PropertyId to, Func<PropertyId, bool>? include = null)
            => Rebound(skin, toSeq(skin.BoundProperties).Filter(id => SkinProperties.Mode(id) == from && (include?.Invoke(id) ?? true))
                .Map(id => (SkinProperties.WithMode(id, to), Optional(skin[id]).Map(binding => Retargeted(binding, from, to)))).Strict());

        public Unit Merge(SkinDefinition basis, SkinDefinition changed)
            => Rebound(skin, toSeq(SkinProperties.All)
                .Filter(id => !string.Equals(basis[id]?.ToText(), changed[id]?.ToText(), StringComparison.Ordinal))
                .Map(id => (id, Optional(changed[id]))).Strict());
    }

    private static Unit Rebound(SkinDefinition skin, Seq<(PropertyId Property, Option<Binding> Binding)> rows) {
        _ = rows.Iter(row => ignore(skin.Unbind(row.Property)));
        return rows.Iter(row => row.Binding.Iter(binding => skin.Bind(row.Property, binding)));
    }

    private static Binding Retargeted(Binding binding, PropertyId from, PropertyId to) {
        PropertyId Moved(PropertyId id) => SkinProperties.Mode(id) == from ? SkinProperties.WithMode(id, to) : id;
        ColourOperand Operand(ColourOperand operand) => operand.IsReference ? ColourOperand.Reference(Moved(operand.Property)) : operand;
        Modifier Altered(Modifier modifier)
            => modifier switch {
                Modifier.Mix mix => new Modifier.Mix(Operand(mix.Operand), mix.Percent),
                Modifier.CopyHue copyHue => new Modifier.CopyHue(Operand(copyHue.Operand)),
                _ => modifier,
            };

        return binding switch {
            { IsInherited: true } => Binding.Inherit(Moved(binding.Source), [.. binding.Modifiers.Select(Altered)]),
            { Kind: PropertyType.Filter } => Binding.Literal(SkinValue.From([.. (binding.Value.Filter ?? []).Select(Altered)])),
            _ => binding,
        };
    }
}
