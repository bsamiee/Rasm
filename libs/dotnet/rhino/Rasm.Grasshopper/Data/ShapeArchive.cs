using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.Reflection;
using Grasshopper2.Types.Assistant;
using GrasshopperIO;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Thinktecture.Internal;

namespace Rasm.Grasshopper.Data;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StoredForm<T>(Action<IWriter, Name, T> Write, Func<IReader, Name, Fin<T>> Read);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ShapeArchive {
    private const string Case = "Case";
    private const string Count = "Count";
    private const string Item = "Item";
    private const string Present = "Present";

    // --- [FORMS]

    public static StoredForm<T> Stored<T>() where T : notnull {
        Option<ITypeAssistant> own = Live(typeof(T));
        return new(
            (writer, name, value) => Written(writer, name, StateShape.Of<T>(), value, own).ThrowIfFail(),
            (reader, name) => Restored(reader, name, StateShape.Of<T>(), own).Bind(static made => Conversions.Cast<T>(made, typeof(T))));
    }

    // --- [CONSTRUCTION]

    internal static Fin<object> Built(StateShape shape, Func<StateMember, Option<object>> member)
        => shape switch {
            StateShape.Record { Members: var members } =>
                from constructor in Optional(shape.Type.GetConstructors()
                        .Where(held => held.GetParameters().All(parameter => members.Exists(candidate => Same(candidate, parameter))))
                        .MaxBy(static held => held.GetParameters().Length))
                    .ToFin(Fault.Of(RhinoReason.Unsupported, shape.Type))
                from arguments in Arguments(constructor.GetParameters(), members, member)
                from made in Try.lift(() => constructor.Invoke([.. arguments])).Run()
                select made,
            StateShape.Value =>
                from factory in Factory(shape.Type).ToFin(Fault.Of(RhinoReason.Unsupported, shape.Type))
                from arguments in Arguments(factory.GetParameters(), Parameters(factory), member)
                from result in Try.lift(() => factory.Invoke(null, [.. arguments])).Run()
                from made in Generic(((Func<Fin<object>, Fin<object>>)Opened).Method, shape.Type, result)
                select made,
            StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Maybe => Fault.Of(RhinoReason.Unsupported, shape.Type),
        };

    internal static Option<object> Member(object owner, StateMember member)
        => member.Key switch {
            Key.Named { Name: var name } => Optional(owner.GetType().GetProperty(name, BindingFlags.Public | BindingFlags.Instance | BindingFlags.IgnoreCase))
                .Bind(property => Optional(property.GetValue(owner)))
                .Bind(Held),
            Key.Ordinal or Key.Handle or Key.Path => None,
        };

    // --- [KEYS]

    internal static Option<Metadata.Keyed> Keyed(Type type)
        => Optional(MetadataLookup.Find(type)).Bind(static held => held.Switch<Option<Metadata.Keyed>>(
            keyedValueObject: static keyed => keyed,
            keyedSmartEnum: static keyed => keyed,
            adHocUnion: static _ => None,
            complexValueObject: static _ => None,
            keylessSmartEnum: static _ => None,
            regularUnion: static _ => None));

    internal static Fin<object> FromKey(Metadata.Keyed keyed, object key)
        => keyed.Switch<Option<TryGetFromKey>>(smartEnum: static held => held.TryGetFromKey, valueObject: static held => Optional(held.TryGetFromKey))
            .ToFin(Fault.Of(RhinoReason.Unsupported, keyed.Type))
            .Bind(read => read(key, out object? made, out object? refusal)
                ? Optional(made).ToFin(Fault.Of(RhinoReason.Missing, key))
                : Fault.Of(RhinoReason.Invalid, key, inner: refusal switch {
                    Error error => error,
                    var other => Error.New(Convert.ToString(other, CultureInfo.InvariantCulture) ?? keyed.Type.Name),
                }));

    // --- [WRITES]

    private static Fin<Unit> Written(IWriter writer, Name name, StateShape shape, object value, Option<ITypeAssistant> assistant)
        => (value, shape) switch {
            (IStorable storable, StateShape.Value) => Fin.Succ(fun(() => writer.Storable(name, storable))()),
            (_, StateShape.Value) => assistant.Match(
                Some: held => Fault.Unless(held.Write(writer, name, value), RhinoReason.Unwritable, shape.Type),
                None: () => (Keyed(shape.Type).Map(keyed => Written(writer, name, StateShape.Of(keyed.KeyType), keyed.GetKey(value), Live(keyed.KeyType)))
                        || Factory(shape.Type).Map(factory => Members(writer.CreateWriter(name), Parameters(factory), value)))
                    .IfNone(() => Fault.Of(RhinoReason.Unsupported, shape.Type))),
            (_, StateShape.Choice { Items: var items }) => items.Find(item => Equals(item.Item, value))
                .ToFin(Fault.Of(RhinoReason.Mismatched, value))
                .Map(item => fun(() => writer.String(name, item.Name))()),
            (_, StateShape.Record { Members: var members }) => Members(writer.CreateWriter(name), members, value),
            (_, StateShape.Cases { Variants: var variants }) =>
                from variant in variants.Find(held => held.Shape.Type == value.GetType()).ToFin(Fault.Of(RhinoReason.Mismatched, value.GetType()))
                let node = writer.CreateWriter(name)
                from named in Fin.Succ(fun(() => node.String(Case, variant.Name))())
                from written in Written(node, Item, variant.Shape, value, Live(variant.Shape.Type))
                select written,
            (IEnumerable items, StateShape.Sequence { Element: var element }) when !Dictionary(shape.Type) =>
                from listed in Fin.Succ(toSeq(items.Cast<object>()))
                let node = writer.CreateWriter(name)
                from counted in Fin.Succ(fun(() => node.Integer32(Count, listed.Count))())
                from written in listed.Map((item, index) => Written(node, new Name(Item, index), element, item, Live(element.Type))).Traverse(static held => held).As()
                select unit,
            (_, StateShape.Sequence) => Fault.Of(RhinoReason.Unsupported, shape.Type),
            (_, StateShape.Maybe { Inner: var inner }) =>
                from held in Fin.Succ(Held(value))
                let node = writer.CreateWriter(name)
                from flagged in Fin.Succ(fun(() => node.Boolean(Present, held.IsSome))())
                from written in held.Traverse(present => Written(node, Item, inner, present, Live(inner.Type))).As()
                select unit,
        };

    private static Fin<Unit> Members(IWriter node, Seq<StateMember> members, object owner)
        => members.Traverse(member => Member(owner, member)
                .Map(held => Written(node, member.Key.Identifier, member.Shape, held, Live(member.Shape.Type)))
                .IfNone(Fin.Succ(unit)))
            .As()
            .Map(static _ => unit);

    // --- [READS]

    private static Fin<object> Restored(IReader reader, Name name, StateShape shape, Option<ITypeAssistant> assistant)
        => shape switch {
            StateShape.Value when shape.Type.IsAssignableTo(typeof(IStorable)) => Optional<object>(reader.Storable(name)).ToFin(Fault.Of(RhinoReason.Missing, name.Label)),
            StateShape.Value => assistant.Match(
                Some: held => Fault.Unless(reader.HasItemOrNode(name), RhinoReason.Missing, name.Label)
                    .Bind(_ => Optional(held.Read(reader, name, out object made) ? made : null).ToFin(Fault.Of(RhinoReason.Unreadable, name.Label))),
                None: () => (Keyed(shape.Type).Map(keyed => Restored(reader, name, StateShape.Of(keyed.KeyType), Live(keyed.KeyType)).Bind(key => FromKey(keyed, key)))
                        || Factory(shape.Type).Map(_ => Node(reader, name).Bind(node => Built(shape, member => Restored(node, member.Key.Identifier, member.Shape, Live(member.Shape.Type)).ToOption()))))
                    .IfNone(() => Fault.Of(RhinoReason.Unsupported, shape.Type))),
            StateShape.Choice { Items: var items } =>
                from text in Text(reader, name)
                from item in items.Find(held => string.Equals(held.Name, text, StringComparison.Ordinal)).ToFin(Fault.Of(RhinoReason.Unreadable, text))
                select item.Item,
            StateShape.Record => Node(reader, name).Bind(node => Built(shape, member => Restored(node, member.Key.Identifier, member.Shape, Live(member.Shape.Type)).ToOption())),
            StateShape.Cases { Variants: var variants } =>
                from node in Node(reader, name)
                from text in Text(node, Case)
                from variant in variants.Find(held => string.Equals(held.Name, text, StringComparison.Ordinal)).ToFin(Fault.Of(RhinoReason.Unreadable, text))
                from made in Restored(node, Item, variant.Shape, Live(variant.Shape.Type))
                select made,
            StateShape.Sequence { Element: var element } =>
                from dense in Fault.Unless(!Dictionary(shape.Type), RhinoReason.Unsupported, shape.Type)
                from node in Node(reader, name)
                from items in toSeq(Enumerable.Range(0, node.TryRead(Count, 0)))
                    .Traverse(index => Restored(node, new Name(Item, index), element, Live(element.Type)))
                    .As()
                from made in Generic(((Func<Type, Seq<object>, object?>)Collected<object>).Method, element.Type, shape.Type, items)
                select made,
            StateShape.Maybe { Inner: var inner } =>
                from node in Node(reader, name)
                from made in node.TryRead(Present, false)
                    ? Restored(node, Item, inner, Live(inner.Type)).Bind(held => Optioned(shape.Type, held))
                    : Optional(Activator.CreateInstance(shape.Type)).ToFin(Fault.Of(RhinoReason.Missing, shape.Type))
                select made,
        };

    private static Fin<object?> Argument(StateMember held, Option<object> given)
        => given.Match(
            Some: value => held.Shape.Type.IsInstanceOfType(value)
                ? Fin.Succ<object?>(value)
                : Optioned(held.Shape.Type, value).Bind(made => Fault.Unless(held.Shape.Type.IsInstanceOfType(made), RhinoReason.Mismatched, held.Name).Map(_ => (object?)made)),
            None: () => held.Shape switch {
                StateShape.Maybe => Fin.Succ(Activator.CreateInstance(held.Shape.Type)),
                StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence
                    => held.Default.Map(static value => (object?)value).ToFin(Fault.Of(RhinoReason.Missing, held.Name)),
            });

    private static Fin<Seq<object?>> Arguments(ParameterInfo[] parameters, Seq<StateMember> members, Func<StateMember, Option<object>> member)
        => toSeq(parameters)
            .Traverse(parameter => members.Find(held => Same(held, parameter))
                .ToFin(Fault.Of(RhinoReason.Missing, parameter.Name ?? parameter.ParameterType.Name))
                .Bind(held => Argument(held, member(held))))
            .As();

    // --- [SHAPES]

    private static Option<ITypeAssistant> Live(Type type) => Optional(TypeAssistantServer.FindByType(type));

    private static Option<MethodInfo> Factory(Type type)
        => toSeq(type.GetMethods(BindingFlags.Public | BindingFlags.Static))
            .Find(method => string.Equals(method.Name, nameof(Fraction.Validated), StringComparison.Ordinal) && method.ReturnType == typeof(Fin<>).MakeGenericType(type));

    private static Seq<StateMember> Parameters(MethodInfo factory)
        => toSeq(factory.GetParameters()).Choose(static parameter => Optional(parameter.Name)
            .Map(name => new StateMember(new Key.Named(name), name, StateShape.Of(parameter.ParameterType))));

    private static bool Same(StateMember member, ParameterInfo parameter)
        => member.Key is Key.Named { Name: var name } && string.Equals(name, parameter.Name, StringComparison.OrdinalIgnoreCase);

    private static bool Dictionary(Type type)
        => toSeq(type.GetInterfaces()).Exists(static held => held.IsConstructedGenericType
            && (held.GetGenericTypeDefinition() == typeof(IReadOnlyDictionary<,>) || held.GetGenericTypeDefinition() == typeof(IDictionary<,>)));

    private static Option<object> Held(object value)
        => value.GetType() switch {
            { IsConstructedGenericType: true } optional when optional.GetGenericTypeDefinition() == typeof(Option<>)
                => Optional(optional.GetProperty(nameof(Option<object>.Case))?.GetValue(value)),
            _ => Some(value),
        };

    private static Fin<object> Optioned(Type optional, object held)
        => optional.IsConstructedGenericType && optional.GetGenericTypeDefinition() == typeof(Option<>)
            ? Generic(((Func<object, object>)Wrapped<object>).Method, optional.GetGenericArguments()[0], held)
            : Fin.Succ(held);

    private static Fin<string> Text(IReader reader, Name name) => Optional(reader.HasItem(name) ? reader.String(name) : null).ToFin(Fault.Of(RhinoReason.Missing, name.Label));

    private static Fin<IReader> Node(IReader reader, Name name) => Optional(reader.FindReader(name)).ToFin(Fault.Of(RhinoReason.Missing, name.Label));

    private static Fin<object> Generic(MethodInfo method, Type argument, params object?[] arguments)
        => Try.lift(() => method.GetGenericMethodDefinition().MakeGenericMethod(argument).Invoke(null, arguments)).Run()
            .Bind(made => made switch {
                Fin<object> outcome => outcome,
                { } held => Fin.Succ(held),
                null => Fault.Of(RhinoReason.Unsupported, argument),
            });

    private static Fin<object> Opened<TValue>(Fin<TValue> made) where TValue : notnull => made.Map(static object (held) => held);

    private static object Wrapped<TInner>(object held) => Optional((TInner)held);

    private static object? Collected<TElement>(Type target, Seq<object> items)
        => target.IsArray ? items.Map(static item => (TElement)item).ToArray() : Activator.CreateInstance(target, [items.Map(static item => (TElement)item).ToArray()]);
}
