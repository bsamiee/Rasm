using System.Collections.Generic;
using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Linq.Expressions;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using PolyType;
using PolyType.Abstractions;
using PolyType.ReflectionProvider;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;

namespace Rasm.UI.Editing.Properties;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IShapeReader<TResult> {
    public TResult Read<T>() where T : notnull;
}

// --- [MODELS] --------------------------------------------------------------------------

public closed partial record StateShape {

    // --- [SHAPES]

    private static readonly AtomHashMap<Type, StateShape> s_shapes = AtomHashMap<Type, StateShape>();
    private static readonly AtomHashMap<Type, HashMap<Key, Func<object, object>>> s_rules = AtomHashMap<Type, HashMap<Key, Func<object, object>>>();
    private static readonly AtomHashMap<Type, Opener> s_openers = AtomHashMap<Type, Opener>();
    private static readonly ReflectionTypeShapeProvider s_provider = ReflectionTypeShapeProvider.Default;
    private static readonly ParameterExpression s_owner = Expression.Parameter(typeof(object));
    private static readonly ParameterExpression s_value = Expression.Parameter(typeof(object));

    public required Type Type { get; init; }

    public static StateShape Of<T>() => Of(typeof(T));

    public static StateShape Of(Type type) => s_shapes.Find(type).IfNone(() => s_shapes.FindOrAdd(type, Shaped(type)));

    public TResult Read<TResult>(IShapeReader<TResult> reader)
        => s_openers.FindOrAdd(Type, () => Activator.CreateInstance(typeof(Opener<>).MakeGenericType(Type)) switch {
            Opener opener => opener,
            _ => Fault.Of(UIReason.Derived, Type).Throw<Opener>(),
        }).Read(reader);

    internal static Option<(Type Key, MethodInfo Read)> Keyed(Type type)
        => toSeq(type.GetInterfaces())
            .Find(static held => held.IsConstructedGenericType && held.GetGenericTypeDefinition() == typeof(IKeyedObject<>))
            .Filter(_ => !Enumerated(type))
            .Map(static held => typeof(IConvertible<>).MakeGenericType(held.GenericTypeArguments))
            .Filter(type.IsAssignableTo)
            .Bind(static convertible => Optional(convertible.GetMethod(nameof(IConvertible<>.ToValue))))
            .Map(static read => (Key: read.ReturnType, Read: read));

    private static bool Enumerated(Type type)
        => toSeq(type.GetCustomAttributesData()).Exists(static held => held.AttributeType == typeof(SmartEnumAttribute)
            || (held.AttributeType.IsConstructedGenericType && held.AttributeType.GetGenericTypeDefinition() == typeof(SmartEnumAttribute<>)));

    private static StateShape Shaped(Type type)
        => type switch {
            { IsGenericType: true } held when held.GetGenericTypeDefinition() == typeof(Option<>) => new Maybe(Of(held.GetGenericArguments()[0])) { Type = type },
            { } items when Enumerated(items) => Chosen(items),
            { } quantity when quantity.IsAssignableTo(typeof(UnitsNet.IQuantity))
                => new Value(new Dimension.Physical(UnitsNet.UnitsNetSetup.Default.Quantities.GetQuantityInfo(quantity).BaseUnitInfo.Value)) { Type = type },
            { } day when day == typeof(NodaTime.LocalDate) => new Value(new Dimension.Time(NodaTime.Duration.FromDays(1))) { Type = type },
            { Namespace: nameof(NodaTime) } => new Value(new Dimension.Time(NodaTime.Duration.FromSeconds(1))) { Type = type },
            _ => Keyed(type).Map(keyed => Of(keyed.Key) with { Type = type }).IfNone(() => Kinded(type, s_provider.GetTypeShape(type))),
        };

    private static StateShape Kinded(Type type, ITypeShape? shape)
        => shape switch {
            IOptionalTypeShape { ElementType.Type: var element } => new Maybe(Of(element)) { Type = type },
            IEnumTypeShape => Chosen(type),
            IEnumerableTypeShape { ElementType.Type: var element } => new Sequence(Of(element)) { Type = type },
            IDictionaryTypeShape { ValueType.Type: var element } => new Sequence(Of(element)) { Type = type },
            ISurrogateTypeShape { SurrogateType.Type: var surrogate } => Of(surrogate) with { Type = type },
            IUnionTypeShape { UnionCases: var cases } => Cased(type, toSeq(cases).Map(static held => held.UnionCaseType.Type)),
            IObjectTypeShape when Closed(type) is { IsEmpty: false } cases => Cased(type, cases),
            IObjectTypeShape { Constructor.Parameters: { Count: > 0 } parameters, Properties: var properties } owner
                when parameters.All(parameter => properties.Any(property => string.Equals(property.Name, parameter.Name, StringComparison.OrdinalIgnoreCase)))
                => new Record(toSeq(properties)
                    .Filter(static property => property is { HasGetter: true, IsGetterPublic: true })
                    .Map(property => Membered(owner, property))) { Type = type },
            _ => new Value(Type.GetTypeCode(type) switch {
                >= TypeCode.SByte and <= TypeCode.UInt64 => Scale.Count.Dimension,
                >= TypeCode.Single and <= TypeCode.Decimal => Scale.Free.Dimension,
                _ => Option<Dimension>.None,
            }) { Type = type },
        };

    private static Choice Chosen(Type type)
        => new(toSeq(type.GetFields(BindingFlags.Public | BindingFlags.Static))
            .Filter(field => field.FieldType == type)
            .Choose(static field => Optional(field.GetValue(null)).Map(item => (Titled(Optional(field.GetCustomAttribute<DisplayAttribute>()), field.Name), item)))) {
            Type = type,
        };

    private static Cases Cased(Type type, Seq<Type> cases)
        => new(cases.Map(static derived => (Titled(Optional(derived.GetCustomAttribute<DisplayAttribute>()), derived.Name), Of(derived)))) {
            Type = type,
            Instances = cases.Choose(Instanced),
        };

    private static Seq<Type> Closed(Type type)
        => toSeq(type.GetCustomAttributesData())
            .Filter(static held => string.Equals(held.AttributeType.FullName, typeof(IsClosedTypeAttribute).FullName, StringComparison.Ordinal))
            .Bind(static held => toSeq(held.NamedArguments))
            .Filter(static argument => string.Equals(argument.MemberName, nameof(IsClosedTypeAttribute.DerivedTypes), StringComparison.Ordinal))
            .Bind(static argument => argument.TypedValue.Value is IEnumerable<CustomAttributeTypedArgument> cases ? toSeq(cases) : [])
            .Choose(static entry => entry.Value is Type derived ? Some(derived) : None)
            .Map(derived => derived.IsGenericTypeDefinition ? derived.MakeGenericType(type.GetGenericArguments()) : derived)
            .Strict();

    private static Option<object> Instanced(Type type)
        => Defaulted(type)
            || toSeq(type.GetConstructors()).Find(static held => held.GetParameters().All(static parameter => parameter.HasDefaultValue))
                .Map(static held => held.Invoke([.. held.GetParameters().Select(static parameter => parameter.DefaultValue)]));

    private static Option<object> Defaulted(Type type)
        => Optional(type.GetProperty(nameof(StateMember.Default), BindingFlags.Public | BindingFlags.Static))
            .Filter(held => held.PropertyType == type)
            .Bind(static held => Optional(held.GetValue(null)));

    // --- [MEMBERS]

    [GeneratedRegex(@"(?<=\p{Ll})(?=\p{Lu})|(?<=\p{Lu})(?=\p{Lu}\p{Ll})")]
    private static partial Regex Boundaries { get; }

    public static string Worded(string name) => Boundaries.Replace(name, " ");

    public Option<string> Named(object value)
        => this switch {
            Choice { Items: var items } => items.Find(item => Equals(item.Item, value)).Map(static item => item.Name),
            Cases { Variants: var cases } => cases.Find(held => held.Shape.Type == value.GetType()).Map(static held => held.Name),
            Value or Record or Sequence or Maybe => None,
        };

    private static string Titled(Option<DisplayAttribute> display, string name) => display.Bind(static held => Optional(held.GetName())).IfNone(() => Worded(name));

    private static Option<TAttribute> Stated<TAttribute>(IPropertyShape property, Option<IParameterShape> parameter) where TAttribute : Attribute
        => Optional(property.AttributeProvider.GetCustomAttribute<TAttribute>(inherit: true))
            || parameter.Bind(static held => Optional(held.AttributeProvider.GetCustomAttribute<TAttribute>(inherit: true)));

    private static StateMember Membered(IObjectTypeShape owner, IPropertyShape property) {
        Option<IParameterShape> parameter = Optional(owner.Constructor)
            .Bind(held => toSeq(held.Parameters).Find(candidate => string.Equals(candidate.Name, property.Name, StringComparison.OrdinalIgnoreCase)));
        Option<MemberInfo> info = Optional(property.MemberInfo);
        return new(new Key.Named(property.Name), Titled(Stated<DisplayAttribute>(property, parameter), property.Name), Of(property.PropertyType.Type)) {
            Help = Stated<DescriptionAttribute>(property, parameter).Map(static held => held.Description),
            Default = Defaulted(owner.Type).Bind(rest => info.Bind(member => Optional(member switch {
                PropertyInfo held => held.GetValue(rest),
                FieldInfo held => held.GetValue(rest),
                _ => null,
            })))
                || parameter.Filter(static held => held.HasDefaultValue).Bind(static held => Optional(held.DefaultValue)),
            Info = info,
            Read = info
                .Map(member => Expression.Lambda<Func<object, object?>>(Expression.Convert(Expression.MakeMemberAccess(Expression.Convert(s_owner, owner.Type), member), typeof(object)), s_owner).Compile())
                .Map<Func<object, Option<object>>>(static read => held => Optional(read(held)))
                .IfNone(static _ => None),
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
        => (owner.IsValueType, owner.GetMethod("<Clone>$")) switch {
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
           select new Func<object, object, Fin<object>>((subject, value) => made(subject, value));

    private static Option<Func<object, object, Fin<object>>> Rebuilt(Type owner, MemberInfo member)
        => toSeq(owner.GetMethods(BindingFlags.Public | BindingFlags.Static))
            .Find(method => string.Equals(method.Name, nameof(Fraction.Validated), StringComparison.Ordinal) && method.ReturnType == typeof(Fin<>).MakeGenericType(owner))
            .Bind(factory => toSeq(factory.GetParameters())
                .Traverse(parameter => Optional(parameter.Name).Bind(name => string.Equals(name, member.Name, StringComparison.OrdinalIgnoreCase)
                    ? Some<Expression>(Expression.Convert(s_value, parameter.ParameterType))
                    : toSeq(owner.GetMember(name, MemberTypes.Property | MemberTypes.Field, BindingFlags.Public | BindingFlags.Instance | BindingFlags.IgnoreCase)).Head
                        .Map<Expression>(held => Expression.Convert(Expression.MakeMemberAccess(Expression.Convert(s_owner, owner), held), parameter.ParameterType))))
                .As()
                .Map(arguments => Expression.Lambda<Func<object, object, Fin<object>>>(
                    Expression.Call(((Func<Fin<object>, Fin<object>>)Boxed).Method.GetGenericMethodDefinition().MakeGenericMethod(owner), Expression.Call(factory, arguments)),
                    s_owner,
                    s_value).Compile()));

    private static Fin<object> Boxed<T>(Fin<T> made) where T : notnull => made.Map(static object (held) => held);

    internal static Option<Func<object, Option<object>>> Factored(Type owner, Type key)
        => from factory in toSeq(owner.GetInterfaces())
               .Find(held => held.IsConstructedGenericType && held.GetGenericTypeDefinition() == typeof(IObjectFactory<,,>) && held.GenericTypeArguments[1] == key)
           let map = owner.GetInterfaceMap(factory)
           from validate in toSeq(map.InterfaceMethods.Zip(map.TargetMethods))
               .Find(static pair => string.Equals(pair.First.Name, nameof(IObjectFactory<,,>.Validate), StringComparison.Ordinal))
               .Map(static pair => pair.Second)
           select new Func<object, Option<object>>(held =>
               new object?[] { held, CultureInfo.InvariantCulture, null } is var arguments && validate.Invoke(null, arguments) is null ? Optional(arguments[2]) : None);

    // --- [RULES]

    internal static HashMap<Key, Func<object, object>> Ruled(Type owner) => s_rules.Find(owner).IfNone(() => s_rules.FindOrAdd(owner, Of(owner).Read(new Erased())));

    private sealed record Erased : IShapeReader<HashMap<Key, Func<object, object>>> {
        public HashMap<Key, Func<object, object>> Read<TOwner>() where TOwner : notnull
            => toSeq(typeof(TOwner).GetInterfaces()).Find(static held => held.IsGenericType && held.GetGenericTypeDefinition() == typeof(IDomains<>))
                .Bind(static held => toSeq(typeof(TOwner).GetInterfaceMap(held).TargetMethods).Head)
                .Bind(static getter => Optional(getter.Invoke(null, parameters: null)))
                .Bind(static held => held is Seq<DomainRule<TOwner>> rules ? Some(rules) : None)
                .Map(static rules => toHashMap(rules.Map(static rule => (rule.Key, new Func<object, object>(owner => rule.Domain((TOwner)owner))))))
                .IfNone(default(HashMap<Key, Func<object, object>>));
    }

    // --- [OPENERS]

    private abstract record Opener {
        internal abstract TResult Read<TResult>(IShapeReader<TResult> reader);
    }

    private sealed record Opener<T> : Opener where T : notnull {
        internal override TResult Read<TResult>(IShapeReader<TResult> reader) => reader.Read<T>();
    }

    // --- [CASES]

    public sealed record Value(Option<Dimension> Dimension) : StateShape;

    public sealed record Choice(Seq<(string Name, object Item)> Items) : StateShape;

    public sealed record Record(Seq<StateMember> Members) : StateShape;

    public sealed record Cases(Seq<(string Name, StateShape Shape)> Variants) : StateShape {
        public Seq<object> Instances { get; internal init; }
    }

    public sealed record Sequence(StateShape Element) : StateShape;

    public sealed record Maybe(StateShape Inner) : StateShape;
}

public sealed record StateMember(Key Key, string Name, StateShape Shape) {
    public Option<string> Help { get; init; }
    public Option<object> Default { get; init; }
    public Func<object, Option<object>> Read { get; internal init; } = static _ => None;
    internal Option<MemberInfo> Info { get; init; }
    internal Option<Func<object, object, Fin<object>>> Written { get; init; }
    internal Option<(double Low, double High)> Range { get; init; }
}
