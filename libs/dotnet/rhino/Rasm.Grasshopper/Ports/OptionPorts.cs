using System.Collections.Generic;
using PolyType.Abstractions;
using Rasm.RhinoCommon.Documents;
using Rasm.UI.Editing.Properties;

namespace Rasm.Grasshopper.Ports;

// --- [MODELS] --------------------------------------------------------------------------

public sealed partial record PortSet {
    private static Inlet Optioned<T>(Slot slot) where T : notnull
        => !slot.Holds(typeof(T)) && StateShape.Of<T>().Source is IObjectTypeShape<T> { Constructor.IsPublic: true } shape
            && shape.Constructor.Accept(new OptionsConstructor<T>(slot.Within(typeof(T)), shape)) is Inlet inlet
            ? inlet
            : Inlet.Failed(Missing(slot, typeof(T)));

    private delegate void Initialize<T>(ref T buffer);

    private sealed record OptionPort<T>(Inlet Inlet, Func<object, Fin<Initialize<T>>> Assign);

    private sealed class OptionsConstructor<T>(Slot slot, IObjectTypeShape<T> shape) : TypeShapeVisitor where T : notnull {
        public override object? VisitConstructor<TDeclaringType, TArgumentState>(IConstructorShape<TDeclaringType, TArgumentState> constructorShape, object? state = null)
            => constructorShape switch {
                IConstructorShape<T, TArgumentState> { Parameters.Count: 0 } simple => Listed(simple.GetDefaultConstructor(), static (ref value) => value),
                IConstructorShape<T, TArgumentState> initialized when initialized.Parameters.All(static parameter =>
                    parameter.Kind is ParameterKind.MemberInitializer || !parameter.IsRequired || parameter.HasDefaultValue)
                    => Listed(initialized.GetArgumentStateConstructor(), initialized.GetParameterizedConstructor().Invoke, initialized.Parameters, static buffer => buffer.Return()),
                _ => null,
            };

        private Inlet Listed<TBuffer>(Func<TBuffer> start, Getter<TBuffer, T> finish, IReadOnlyList<IParameterShape>? arguments = null, Action<TBuffer>? release = null) {
            T Make(Initialize<TBuffer>[] initialize) {
                TBuffer buffer = start();
                try {
                    foreach (Initialize<TBuffer> assign in initialize) assign(ref buffer);
                    return finish(ref buffer);
                } finally {
                    release?.Invoke(buffer);
                }
            }

            OptionProperty<T, TBuffer> read = new(slot, Make([]), arguments);
            Seq<OptionPort<TBuffer>> writable = toSeq(shape.Properties).Choose(property => Optional(property.Accept(read) as OptionPort<TBuffer>)).Strict();
            Seq<OptionPort<TBuffer>> offered = writable.Filter(static option => option.Inlet.Errors.IsEmpty).Strict();
            return new Inlet(Placed(offered.Bind(static option => option.Inlet.Ports), new Placement.Optional(slot.Category(typeof(T)))),
                at => offered.Traverse(option => option.Inlet.Read(at).Bind(value => Optional(value).Traverse(option.Assign).As())).As()
                    .Map(object? (options) => {
                        Initialize<TBuffer>[] initialize = [.. options.Somes()];
                        return new Func<T>(() => Make(initialize));
                    })) {
                Errors = offered.IsEmpty ? writable.Bind(static option => option.Inlet.Errors).Strict() : [],
            };
        }
    }

    private sealed class OptionProperty<T, TBuffer>(Slot slot, T sample, IReadOnlyList<IParameterShape>? arguments) : TypeShapeVisitor where T : notnull {
        public override object? VisitProperty<TDeclaringType, TPropertyType>(IPropertyShape<TDeclaringType, TPropertyType> propertyShape, object? state = null) {
            if (propertyShape is not { IsField: false, HasGetter: true, IsGetterPublic: true } || sample is not TDeclaringType example) return null;
            Setter<TBuffer, TPropertyType>? assign = arguments is null
                ? propertyShape is IPropertyShape<TBuffer, TPropertyType> { HasSetter: true, IsSetterPublic: true } property ? property.GetSetter() : null
                : arguments.OfType<IParameterShape<TBuffer, TPropertyType>>().FirstOrDefault(parameter => parameter.IsPublic
                    && (parameter.MemberInfo is { } member && member == propertyShape.MemberInfo
                        || string.Equals(parameter.Name, propertyShape.Name, StringComparison.OrdinalIgnoreCase)))?.GetSetter();
            if (assign is null) return null;
            Slot field = slot.Under(typeof(T), propertyShape.Name) with { Fallback = Optional<object>(propertyShape.GetGetter()(ref example)) };
            return new OptionPort<TBuffer>(StateShape.Of(propertyShape.PropertyType.Type).Read(new Opening.Plain(field)),
                value => value is TPropertyType typed
                    ? Fin.Succ<Initialize<TBuffer>>((ref buffer) => assign(ref buffer, typed))
                    : Fault.Of(RhinoReason.Mismatched, (field, value.GetType())));
        }
    }
}
