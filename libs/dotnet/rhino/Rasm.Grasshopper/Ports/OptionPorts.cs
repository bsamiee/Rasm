using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using PolyType.Abstractions;
using Rasm.RhinoCommon.Documents;
using Rasm.Skia.Editing.Properties;

namespace Rasm.Grasshopper.Ports;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal sealed class OptionPorts(Slot slot) : IShapeReader<Inlet> {
    public Inlet Read<T>() where T : notnull
        => !slot.Holds(typeof(T)) && StateShape.Of<T>().Source is IObjectTypeShape<T> { Constructor.IsPublic: true } shape
            && shape.Constructor.Accept(new OptionsConstructor<T>(slot.Within(typeof(T)), shape)) is Inlet inlet
            ? inlet
            : Inlet.Failed(slot.Missing(typeof(T)));

    private delegate TBuffer Apply<TBuffer>(TBuffer buffer);

    private sealed record OptionPort<TBuffer>(Inlet Inlet, Func<object, Fin<Apply<TBuffer>>> Assign);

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
            T Make(Seq<Apply<TBuffer>> initialize) {
                TBuffer buffer = start();
                try {
                    buffer = initialize.Fold(buffer, static (held, apply) => apply(held));
                    return finish(ref buffer);
                } finally {
                    release?.Invoke(buffer);
                }
            }

            OptionProperty<T, TBuffer> read = new(slot, Make([]), arguments);
            Seq<OptionPort<TBuffer>> writable = toSeq(shape.Properties).Choose(property => Optional(property.Accept(read) as OptionPort<TBuffer>)).Strict();
            Seq<OptionPort<TBuffer>> offered = writable.Filter(static option => option.Inlet.Errors.IsEmpty).Strict();
            return new Inlet(Slot.Placed(offered.Bind(static option => option.Inlet.Ports), new Placement.Optional(slot.Category(typeof(T)))),
                at => offered.Traverse(option => option.Inlet.Read(at).Bind(value => Optional(value).Traverse(option.Assign).As())).As()
                    .Map(object? (options) => {
                        Seq<Apply<TBuffer>> initialize = options.Somes().Strict();
                        return new Func<T>(() => Make(initialize));
                    })) {
                Errors = offered.IsEmpty ? writable.Bind(static option => option.Inlet.Errors).Strict() : [],
            };
        }
    }

    private sealed class OptionProperty<T, TBuffer>(Slot slot, T sample, IReadOnlyList<IParameterShape>? arguments) : TypeShapeVisitor where T : notnull {
        public override object? VisitProperty<TDeclaringType, TPropertyType>(IPropertyShape<TDeclaringType, TPropertyType> propertyShape, object? state = null)
            => propertyShape is { IsField: false, HasGetter: true, IsGetterPublic: true } && sample is TDeclaringType example
                ? (arguments is null
                        ? propertyShape is IPropertyShape<TBuffer, TPropertyType> { HasSetter: true, IsSetterPublic: true } property
                            ? Optional(property.GetSetter())
                            : None
                        : Optional(arguments.OfType<IParameterShape<TBuffer, TPropertyType>>().FirstOrDefault(parameter => parameter.IsPublic
                            && (parameter.MemberInfo is { } member && member == propertyShape.MemberInfo
                                || string.Equals(parameter.Name, propertyShape.Name, StringComparison.OrdinalIgnoreCase))))
                            .Map(static parameter => parameter.GetSetter()))
                    .Map(assign => {
                        Slot field = slot.Under(typeof(T), propertyShape.Name) with {
                            Fallback = Optional<object>(propertyShape.GetGetter()(ref example)),
                            Range = Slot.RangeOf(propertyShape.AttributeProvider.GetCustomAttribute<RangeAttribute>(inherit: true)),
                        };
                        return (object)new OptionPort<TBuffer>(Inlet.Plain(propertyShape.PropertyType.Type, field),
                            value => value is TPropertyType typed
                                ? Fin.Succ<Apply<TBuffer>>(buffer => {
                                    assign(ref buffer, typed);
                                    return buffer;
                                })
                                : Fault.Of(RhinoReason.Mismatched, (field, value.GetType())));
                    })
                    .ValueUnsafe()
                : null;
    }
}
