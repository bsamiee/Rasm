using Grasshopper2.UI.Skinning;
using Rasm.Grasshopper.Types;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Settings;
using Wacton.Unicolour;

namespace Rasm.Grasshopper.Styling;

public closed record SkinEdit(PropertyId Property) {
    public sealed record Set(PropertyId Property, Binding Binding) : SkinEdit(Property);

    public sealed record Clear(PropertyId Property) : SkinEdit(Property);

    public static Fin<SkinDefinition> Parse(string text) {
        SkinDefinition skin = SkinDefinition.Parse(text, out string[] diagnostics);
        return diagnostics.Length == 0 ? skin : Fault.Of(RhinoReason.Invalid, toSeq(diagnostics));
    }

    public static Fin<SkinDefinition> Apply(SkinDefinition basis, Seq<SkinEdit> edits) {
        SkinDefinition result = basis.Duplicate();
        Seq<SkinEdit> effective = toSeq(edits.GroupBy(static edit => edit.Property).Select(static group => group.Last())).Strict();
        return from valid in effective.FoldM(unit, static (_, edit) => Fault.Unless(SkinProperties.IsValid(edit.Property), RhinoReason.Invalid, edit.Property)).As()
               from cleared in Try.lift(() => effective.Iter(edit => ignore(result.Unbind(edit.Property)))).Run()
               from placed in toSeq(effective.OfType<Set>()).FoldM(unit, (_, edit) => Try.lift(() => {
                   result.Bind(edit.Property, edit.Binding);
                   return unit;
               }).Run().MapFail(error => Fault.Of(RhinoReason.Invalid, SkinProperties.ToToken(edit.Property), inner: error))).As()
               select result;
    }
}

public sealed record TintedSkin(Unicolour Neutral, Unicolour Accent) {
    public Seq<SkinEdit> Apply(SkinDefinition basis) {
        ColorModifier.Tint tint = new(Neutral, Accent);
        return toSeq(basis.BoundProperties).Choose(id => Tinted(id, basis[id], tint)).Strict();
    }

    private static Option<SkinEdit> Tinted(PropertyId id, Binding binding, ColorModifier.Tint tint)
        => (SkinProperties.Family(id), SkinProperties.Variant(id).HasFlag(PropertyId.Tentative), binding) switch {
            (PropertyId.Messaging or PropertyId.Icons, _, _) or (_, true, _) => None,
            (_, _, { IsInherited: false, Kind: PropertyType.Colour }) =>
                Some<SkinEdit>(new SkinEdit.Set(id, Binding.Literal(SkinValue.From(HostValues.ToColour(tint.Of(HostValues.ToUnicolour(binding.Value.Colour))))))),
            _ => None,
        };
}
