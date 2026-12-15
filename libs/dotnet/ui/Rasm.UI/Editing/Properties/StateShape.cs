using System.Collections.Generic;
using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Linq.Expressions;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using PolyType.Abstractions;
using PolyType.ReflectionProvider;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Thinktecture.Internal;

namespace Rasm.UI.Editing.Properties;

// --- [MODELS] --------------------------------------------------------------------------

public closed partial record StateShape {

    // --- [SHAPES]

    private const string Clone = "<Clone>$";

    private static readonly AtomHashMap<Type, StateShape> s_shapes = AtomHashMap<Type, StateShape>();
    private static readonly AtomHashMap<Type, HashMap<Key, Func<object, object>>> s_rules = AtomHashMap<Type, HashMap<Key, Func<object, object>>>();
    private static readonly ReflectionTypeShapeProvider s_provider = ReflectionTypeShapeProvider.Default;
    private static readonly ParameterExpression s_owner = Expression.Parameter(typeof(object));
    private static readonly ParameterExpression s_value = Expression.Parameter(typeof(object));
    private static readonly MethodInfo s_erased = ((Func<Seq<DomainRule<object>>, HashMap<Key, Func<object, object>>>)Erased<object>).Method.GetGenericMethodDefinition();

    public required Type Type { get; init; }

    public static StateShape Of<T>() => Of(typeof(T));

    public static StateShape Of(Type type) => s_shapes.FindOrAdd(type, () => Shaped(type));

    private static StateShape Shaped(Type type) => (Wrapped(type) || Chosen(type) || Cased(type) || Measured(type) || Listed(type)).IfNone(() => Structured(type));

    private static Option<StateShape> Wrapped(Type type)
        => (Nullable.GetUnderlyingType(type), type) switch {
            ({ } inner, _) => new Optional(Of(inner)) { Type = type },
            (_, { IsGenericType: true } held) when held.GetGenericTypeDefinition() == typeof(Option<>) && held.GetGenericArguments() is [var inner]
                => new Optional(Of(inner)) { Type = type },
            _ => None,
        };

    private static Option<StateShape> Chosen(Type type)
        => (type.IsEnum, MetadataLookup.Find(type)) switch {
            (true, _) or (_, Metadata.Keyed.SmartEnum or Metadata.KeylessSmartEnum) => new Choice(toSeq(type.GetFields(BindingFlags.Public | BindingFlags.Static))
                .Filter(field => field.FieldType == type)
                .Choose(static field => Prelude.Optional(field.GetValue(null))
                    .Map(item => (Titled(Prelude.Optional(field.GetCustomAttribute<DisplayAttribute>()), field.Name), item)))) { Type = type },
            _ => None,
        };

    private static Option<StateShape> Cased(Type type)
        => toSeq(type.GetCustomAttributesData()).Find(static held => held.AttributeType.FullName == typeof(IsClosedTypeAttribute).FullName)
            .Map(held => toSeq(held.NamedArguments)
                .Filter(static argument => argument.MemberName == nameof(IsClosedTypeAttribute.DerivedTypes))
                .Bind(static argument => argument.TypedValue.Value is IEnumerable<CustomAttributeTypedArgument> cases ? toSeq(cases) : Seq<CustomAttributeTypedArgument>())
                .Choose(static entry => entry.Value is Type derived ? Some(derived) : None)
                .Map(derived => derived.IsGenericTypeDefinition ? derived.MakeGenericType(type.GetGenericArguments()) : derived)
                .Strict())
            .Map<StateShape>(cases => new Cases(
                cases.Map(static derived => (Titled(Prelude.Optional(derived.GetCustomAttribute<DisplayAttribute>()), derived.Name), Of(derived)))) {
                Type = type,
                Instances = cases.Choose(Instanced),
            });

    private static Option<object> Instanced(Type type)
        => toSeq(type.GetConstructors()).Find(static held => held.GetParameters().All(static parameter => parameter.HasDefaultValue))
            .Map(static held => held.Invoke([.. held.GetParameters().Select(static parameter => parameter.DefaultValue)]));

    private static Option<StateShape> Measured(Type type)
        => (type, MetadataLookup.Find(type)) switch {
            (_, Metadata.Keyed.ValueObject { KeyType: var key }) => Of(key) with { Type = type },
            ({ } quantity, _) when quantity.IsAssignableTo(typeof(UnitsNet.IQuantity))
                => new Value(new Quantity.Unit(UnitsNet.UnitsNetSetup.Default.Quantities.GetQuantityInfo(quantity).BaseUnitInfo.Value)) { Type = type },
            ({ } day, _) when day == typeof(NodaTime.LocalDate) => new Value(new Quantity.Time(NodaTime.Duration.FromDays(1))) { Type = type },
            ({ Namespace: nameof(NodaTime) }, _) => new Value(new Quantity.Time(NodaTime.Duration.FromSeconds(1))) { Type = type },
            _ => None,
        };

    private static Option<StateShape> Listed(Type type)
        => s_provider.GetTypeShape(type) switch {
            IEnumerableTypeShape { ElementType.Type: var element } => new Sequence(Of(element)) { Type = type },
            IDictionaryTypeShape { ValueType.Type: var element } => new Sequence(Of(element)) { Type = type },
            _ => None,
        };

    private static StateShape Structured(Type type)
        => s_provider.GetTypeShape(type) switch {
            IObjectTypeShape { Properties: { Count: > 0 } properties } owner
                when owner.IsRecordType || owner.IsTupleType || properties.Any(static property => property is { HasSetter: true, IsSetterPublic: true })
                => new Record(toSeq(properties)
                    .Filter(static property => property is { HasGetter: true, IsGetterPublic: true })
                    .Map(property => Membered(owner, property))) { Type = type },
            _ => new Value(Type.GetTypeCode(type) switch {
                >= TypeCode.SByte and <= TypeCode.UInt64 => Scale.Count.Quantity,
                >= TypeCode.Single and <= TypeCode.Decimal => Scale.Free.Quantity,
                _ => Option<Quantity>.None,
            }) { Type = type },
        };

    // --- [MEMBERS]

    [GeneratedRegex(@"(?<=\p{Ll})(?=\p{Lu})|(?<=\p{Lu})(?=\p{Lu}\p{Ll})")]
    private static partial Regex Boundaries();

    internal static string Worded(string name) => Boundaries().Replace(name, " ");

    internal static Func<object, object?> Held(MemberInfo member)
        => member switch {
            PropertyInfo property => property.GetValue,
            FieldInfo field => field.GetValue,
            _ => static _ => null,
        };

    internal static Type Typed(MemberInfo member)
        => member switch {
            PropertyInfo property => property.PropertyType,
            FieldInfo field => field.FieldType,
            _ => typeof(object),
        };

    private static string Titled(Option<DisplayAttribute> display, string name) => display.Bind(static held => Prelude.Optional(held.GetName())).IfNone(() => Worded(name));

    private static Option<TAttribute> Stated<TAttribute>(IPropertyShape property, Option<IParameterShape> parameter) where TAttribute : Attribute
        => Prelude.Optional(property.AttributeProvider.GetCustomAttribute<TAttribute>())
            || parameter.Bind(static held => Prelude.Optional(held.AttributeProvider.GetCustomAttribute<TAttribute>()));

    private static Member Membered(IObjectTypeShape owner, IPropertyShape property) {
        Option<IParameterShape> parameter = Prelude.Optional(owner.Constructor)
            .Bind(held => toSeq(held.Parameters).Find(candidate => string.Equals(candidate.Name, property.Name, StringComparison.OrdinalIgnoreCase)));
        Option<MemberInfo> info = Prelude.Optional(property.MemberInfo);
        return new(new Key.Named(property.Name), Titled(Stated<DisplayAttribute>(property, parameter), property.Name), Of(property.PropertyType.Type)) {
            Help = Stated<DescriptionAttribute>(property, parameter).Map(static held => held.Description),
            Default = Prelude.Optional(owner.Type.GetProperty(nameof(Member.Default), BindingFlags.Public | BindingFlags.Static))
                    .Filter(held => held.PropertyType == owner.Type)
                    .Bind(static held => Prelude.Optional(held.GetValue(null)))
                    .Bind(rest => info.Bind(member => Prelude.Optional(Held(member)(rest))))
                || parameter.Filter(static held => held.HasDefaultValue).Bind(static held => Prelude.Optional(held.DefaultValue)),
            Info = info,
            Written = info.Bind(member => Cloned(owner.Type, member) || Rebuilt(owner.Type, member)),
            Range = Stated<RangeAttribute>(property, parameter)
                .Map(static held => (Convert.ToDouble(held.Minimum, CultureInfo.InvariantCulture), Convert.ToDouble(held.Maximum, CultureInfo.InvariantCulture))),
        };
    }

    // --- [WRITES]

    private static Option<Type> Assigned(MemberInfo member)
        => member switch {
            PropertyInfo { SetMethod.IsPublic: true, PropertyType: var held } => held,
            FieldInfo { IsInitOnly: false, IsPublic: true, FieldType: var held } => held,
            _ => None,
        };

    private static Option<Expression> Copied(Type owner)
        => (owner.IsValueType, owner.GetMethod(Clone)) switch {
            (true, _) => Expression.Convert(s_owner, owner),
            (_, { } clone) => Expression.Convert(Expression.Call(Expression.Convert(s_owner, owner), clone), owner),
            _ => None,
        };

    private static Option<Func<object, object, Fin<object>>> Cloned(Type owner, MemberInfo member)
        => from held in Assigned(member)
           from source in Copied(owner)
           let copy = Expression.Variable(owner)
           let made = Expression.Lambda<Func<object, object, object>>(
               Expression.Block(
                   [copy],
                   Expression.Assign(copy, source),
                   Expression.Assign(Expression.MakeMemberAccess(copy, member), Expression.Convert(s_value, held)),
                   Expression.Convert(copy, typeof(object))),
               s_owner, s_value).Compile()
           select new Func<object, object, Fin<object>>((subject, value) => FinSucc(made(subject, value)));

    private static Option<Func<object, object, Fin<object>>> Rebuilt(Type owner, MemberInfo member)
        => toSeq(owner.GetMethods(BindingFlags.Public | BindingFlags.Static))
            .Find(method => method.Name == nameof(Fraction.Validated) && method.ReturnType == typeof(Fin<>).MakeGenericType(owner))
            .Bind(factory => toSeq(factory.GetParameters()).Traverse(parameter => Supplied(owner, member, parameter)).As()
                .Map(arguments => Expression.Lambda<Func<object, object, Fin<object>>>(
                    Expression.Call(typeof(StateShape), nameof(Boxed), [owner], Expression.Call(factory, arguments)), s_owner, s_value).Compile()));

    private static Option<Expression> Supplied(Type owner, MemberInfo member, ParameterInfo parameter)
        => Prelude.Optional(parameter.Name).Bind(name => string.Equals(name, member.Name, StringComparison.OrdinalIgnoreCase)
            ? Some<Expression>(Expression.Convert(s_value, parameter.ParameterType))
            : toSeq(owner.GetMember(name, MemberTypes.Property | MemberTypes.Field, BindingFlags.Public | BindingFlags.Instance | BindingFlags.IgnoreCase)).Head
                .Map<Expression>(held => Expression.Convert(Expression.MakeMemberAccess(Expression.Convert(s_owner, owner), held), parameter.ParameterType)));

    private static Fin<object> Boxed<T>(Fin<T> made) where T : notnull => made.Map(static object (held) => held);

    // --- [RULES]

    internal static HashMap<Key, Func<object, object>> Ruled(Type owner)
        => s_rules.FindOrAdd(owner, () => toSeq(owner.GetInterfaces()).Find(static held => held.IsGenericType && held.GetGenericTypeDefinition() == typeof(IDomains<>))
            .Bind(held => toSeq(owner.GetInterfaceMap(held).TargetMethods).Head)
            .Bind(static getter => Prelude.Optional(getter.Invoke(null, null)))
            .Bind(rules => Prelude.Optional(s_erased.MakeGenericMethod(owner).Invoke(null, [rules])))
            .Bind(static held => held is HashMap<Key, Func<object, object>> erased ? Some(erased) : None)
            .IfNone(default(HashMap<Key, Func<object, object>>)));

    private static HashMap<Key, Func<object, object>> Erased<TOwner>(Seq<DomainRule<TOwner>> rules) where TOwner : notnull
        => toHashMap(rules.Map(static rule => (rule.Key, new Func<object, object>(owner => rule.Domain((TOwner)owner)))));

    // --- [CASES]

    public sealed record Value(Option<Quantity> Quantity) : StateShape;

    public sealed record Choice(Seq<(string Name, object Item)> Items) : StateShape;

    public sealed record Record(Seq<Member> Members) : StateShape;

    public sealed record Cases(Seq<(string Name, StateShape Shape)> Of) : StateShape {
        public new Seq<(string Name, StateShape Shape)> Of { get; init; } = Of;
        internal Seq<object> Instances { get; init; }
    }

    public sealed record Sequence(StateShape Element) : StateShape;

    public sealed record Optional(StateShape Of) : StateShape {
        public new StateShape Of { get; init; } = Of;
    }

    public sealed record Member(Key Key, string Name, StateShape Shape) {
        public Option<string> Help { get; init; }
        public Option<object> Default { get; init; }
        internal Option<MemberInfo> Info { get; init; }
        internal Option<Func<object, object, Fin<object>>> Written { get; init; }
        internal Option<(double Low, double High)> Range { get; init; }
    }
}
