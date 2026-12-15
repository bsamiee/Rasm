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
using Thinktecture.Internal;

namespace Rasm.UI.Editing.Properties;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IShapeReader<R> {
    public R Read<T>() where T : notnull;
}

// --- [MODELS] --------------------------------------------------------------------------

public closed partial record StateShape {

    // --- [SHAPES]

    private const string Clone = "<Clone>$";

    private static readonly AtomHashMap<Type, StateShape> s_shapes = AtomHashMap<Type, StateShape>();
    private static readonly AtomHashMap<Type, HashMap<Key, Func<object, object>>> s_rules = AtomHashMap<Type, HashMap<Key, Func<object, object>>>();
    private static readonly AtomHashMap<Type, Opener> s_openers = AtomHashMap<Type, Opener>();
    private static readonly ReflectionTypeShapeProvider s_provider = ReflectionTypeShapeProvider.Default;
    private static readonly ParameterExpression s_owner = Expression.Parameter(typeof(object));
    private static readonly ParameterExpression s_value = Expression.Parameter(typeof(object));

    public required Type Type { get; init; }

    public static StateShape Of<T>() => Of(typeof(T));

    public static StateShape Of(Type type) => s_shapes.FindOrAdd(type, () => Shaped(type));

    public R Read<R>(IShapeReader<R> reader)
        => s_openers.FindOrAdd(Type, () => Activator.CreateInstance(typeof(Opener<>).MakeGenericType(Type)) switch {
            Opener opener => opener,
            _ => Fault.Of(UIReason.Derived, Type).Throw<Opener>(),
        }).Read(reader);

    private static StateShape Shaped(Type type)
        => (type, MetadataLookup.Find(type)) switch {
            ( { IsGenericType: true } held, _) when held.GetGenericTypeDefinition() == typeof(Option<>) => new Optional(Of(held.GetGenericArguments()[0])) { Type = type },
            (_, Metadata.Keyed.SmartEnum { Items.Value: var items }) => Chosen(type, toSeq(items).Map(static item => (item.Identifier, item.Item))),
            (_, Metadata.KeylessSmartEnum { Items.Value: var items }) => Chosen(type, toSeq(items).Map(static item => (item.Identifier, item.Item))),
            (_, Metadata.Keyed.ValueObject { KeyType: var key }) => Of(key) with { Type = type },
            ( { } quantity, _) when quantity.IsAssignableTo(typeof(UnitsNet.IQuantity))
                => new Value(new Quantity.Unit(UnitsNet.UnitsNetSetup.Default.Quantities.GetQuantityInfo(quantity).BaseUnitInfo.Value)) { Type = type },
            ( { } day, _) when day == typeof(NodaTime.LocalDate) => new Value(new Quantity.Time(NodaTime.Duration.FromDays(1))) { Type = type },
            ( { Namespace: nameof(NodaTime) }, _) => new Value(new Quantity.Time(NodaTime.Duration.FromSeconds(1))) { Type = type },
            _ => Kinded(type, s_provider.GetTypeShape(type)),
        };

    private static StateShape Kinded(Type type, ITypeShape? shape)
        => shape switch {
            IOptionalTypeShape { ElementType.Type: var element } => new Optional(Of(element)) { Type = type },
            IEnumTypeShape => Chosen(type, toSeq(Enum.GetNames(type)).Map(name => (name, Enum.Parse(type, name)))),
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
                >= TypeCode.SByte and <= TypeCode.UInt64 => Scale.Count.Quantity,
                >= TypeCode.Single and <= TypeCode.Decimal => Scale.Free.Quantity,
                _ => Option<Quantity>.None,
            }) { Type = type },
        };

    private static Choice Chosen(Type type, Seq<(string Identifier, object Item)> items)
        => new(items.Map(item => (Titled(Prelude.Optional(type.GetField(item.Identifier)).Bind(static field => Prelude.Optional(field.GetCustomAttribute<DisplayAttribute>())), item.Identifier), item.Item))) {
            Type = type,
        };

    private static Cases Cased(Type type, Seq<Type> cases)
        => new(cases.Map(static derived => (Titled(Prelude.Optional(derived.GetCustomAttribute<DisplayAttribute>()), derived.Name), Of(derived)))) {
            Type = type,
            Instances = cases.Choose(Instanced),
        };

    private static Seq<Type> Closed(Type type)
        => toSeq(type.GetCustomAttributesData())
            .Filter(static held => held.AttributeType.FullName == typeof(IsClosedTypeAttribute).FullName)
            .Bind(static held => toSeq(held.NamedArguments))
            .Filter(static argument => argument.MemberName == nameof(IsClosedTypeAttribute.DerivedTypes))
            .Bind(static argument => argument.TypedValue.Value is IEnumerable<CustomAttributeTypedArgument> cases ? toSeq(cases) : [])
            .Choose(static entry => entry.Value is Type derived ? Some(derived) : None)
            .Map(derived => derived.IsGenericTypeDefinition ? derived.MakeGenericType(type.GetGenericArguments()) : derived)
            .Strict();

    private static Option<object> Instanced(Type type)
        => Defaulted(type)
            || toSeq(type.GetConstructors()).Find(static held => held.GetParameters().All(static parameter => parameter.HasDefaultValue))
                .Map(static held => held.Invoke([.. held.GetParameters().Select(static parameter => parameter.DefaultValue)]));

    private static Option<object> Defaulted(Type type)
        => Prelude.Optional(type.GetProperty(nameof(Member.Default), BindingFlags.Public | BindingFlags.Static))
            .Filter(held => held.PropertyType == type)
            .Bind(static held => Prelude.Optional(held.GetValue(null)));

    // --- [MEMBERS]

    [GeneratedRegex(@"(?<=\p{Ll})(?=\p{Lu})|(?<=\p{Lu})(?=\p{Lu}\p{Ll})")]
    private static partial Regex Boundaries();

    internal static string Worded(string name) => Boundaries().Replace(name, " ");

    internal Option<string> Named(object value)
        => this switch {
            Choice { Items: var items } => items.Find(item => Equals(item.Item, value)).Map(static item => item.Name),
            Cases { Of: var cases } => cases.Find(held => held.Shape.Type == value.GetType()).Map(static held => held.Name),
            Value or Record or Sequence or Optional => None,
        };

    private static string Titled(Option<DisplayAttribute> display, string name) => display.Bind(static held => Prelude.Optional(held.GetName())).IfNone(() => Worded(name));

    private static Option<TAttribute> Stated<TAttribute>(IPropertyShape property, Option<IParameterShape> parameter) where TAttribute : Attribute
        => Prelude.Optional(property.AttributeProvider.GetCustomAttribute<TAttribute>(inherit: true))
            || parameter.Bind(static held => Prelude.Optional(held.AttributeProvider.GetCustomAttribute<TAttribute>(inherit: true)));

    private static Member Membered(IObjectTypeShape owner, IPropertyShape property) {
        Option<IParameterShape> parameter = Prelude.Optional(owner.Constructor)
            .Bind(held => toSeq(held.Parameters).Find(candidate => string.Equals(candidate.Name, property.Name, StringComparison.OrdinalIgnoreCase)));
        Option<MemberInfo> info = Prelude.Optional(property.MemberInfo);
        return new(new Key.Named(property.Name), Titled(Stated<DisplayAttribute>(property, parameter), property.Name), Of(property.PropertyType.Type)) {
            Help = Stated<DescriptionAttribute>(property, parameter).Map(static held => held.Description),
            Default = Defaulted(owner.Type).Bind(rest => info.Bind(member => Prelude.Optional(member switch {
                PropertyInfo held => held.GetValue(rest),
                FieldInfo held => held.GetValue(rest),
                _ => null,
            })))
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

    internal static Option<Func<object, Option<object>>> Factored(Type owner, Type key)
        => from factory in toSeq(owner.GetInterfaces())
               .Find(held => held.IsConstructedGenericType && held.GetGenericTypeDefinition() == typeof(IObjectFactory<,,>) && held.GenericTypeArguments[1] == key)
           let map = owner.GetInterfaceMap(factory)
           from validate in toSeq(map.InterfaceMethods.Zip(map.TargetMethods))
               .Find(static pair => pair.First.Name == nameof(IObjectFactory<,,>.Validate))
               .Map(static pair => pair.Second)
           select new Func<object, Option<object>>(held =>
               new object?[] { held, CultureInfo.InvariantCulture, null } is var arguments && validate.Invoke(null, arguments) is null ? Prelude.Optional(arguments[2]) : None);

    // --- [RULES]

    internal static HashMap<Key, Func<object, object>> Ruled(Type owner) => s_rules.FindOrAdd(owner, () => Of(owner).Read(new Erased()));

    private sealed record Erased : IShapeReader<HashMap<Key, Func<object, object>>> {
        public HashMap<Key, Func<object, object>> Read<TOwner>() where TOwner : notnull
            => toSeq(typeof(TOwner).GetInterfaces()).Find(static held => held.IsGenericType && held.GetGenericTypeDefinition() == typeof(IDomains<>))
                .Bind(static held => toSeq(typeof(TOwner).GetInterfaceMap(held).TargetMethods).Head)
                .Bind(static getter => Prelude.Optional(getter.Invoke(null, null)))
                .Bind(static held => held is Seq<DomainRule<TOwner>> rules ? Some(rules) : None)
                .Map(static rules => toHashMap(rules.Map(static rule => (rule.Key, new Func<object, object>(owner => rule.Domain((TOwner)owner))))))
                .IfNone(default(HashMap<Key, Func<object, object>>));
    }

    // --- [OPENERS]

    private abstract record Opener {
        internal abstract R Read<R>(IShapeReader<R> reader);
    }

    private sealed record Opener<T> : Opener where T : notnull {
        internal override R Read<R>(IShapeReader<R> reader) => reader.Read<T>();
    }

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
