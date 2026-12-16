using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using Grasshopper2.Types.Assistant;
using GrasshopperIO;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing.Properties;
using Thinktecture.Internal;

namespace Rasm.Grasshopper.Data;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StoredForm<T>(Func<IWriter, Name, T, Fin<Unit>> Write, Func<IReader, Name, Fin<T>> Read);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ShapeArchive {
    private const string Case = "Case";
    private const string Count = "Count";
    private const string Item = "Item";
    private const string Present = "Present";
    private static readonly Eraser s_eraser = new();

    // --- [FORMS]

    public static StoredForm<T> Stored<T>() where T : notnull {
        Option<ITypeAssistant> own = Live(typeof(T));
        return new(
            (writer, name, value) => Written(writer, name, StateShape.Of<T>(), value, own),
            (reader, name) => Restored(reader, name, StateShape.Of<T>(), own).Bind(static made => Conversions.Cast<T>(made, typeof(T))));
    }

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
            (IStorable storable, StateShape.Value) => fun(() => writer.Storable(name, storable))(),
            (_, StateShape.Value { Members: var members }) => assistant.Match(
                Some: held => Fault.Unless(held.Write(writer, name, value), RhinoReason.Unwritable, shape.Type),
                None: () => Keyed(shape.Type).Map(keyed => Written(writer, name, StateShape.Of(keyed.KeyType), keyed.GetKey(value), Live(keyed.KeyType)))
                    .IfNone(() => members.IsEmpty switch {
                        true => Fault.Of(RhinoReason.Unsupported, shape.Type),
                        false => Members(writer.CreateWriter(name), members, value),
                    })),
            (_, StateShape.Choice) => shape.Named(value).ToFin(Fault.Of(RhinoReason.Mismatched, value)).Map(text => fun(() => writer.String(name, text))()),
            (_, StateShape.Record { Members: var members }) => Members(writer.CreateWriter(name), members, value),
            (_, StateShape.Cases) =>
                from text in shape.Named(value).ToFin(Fault.Of(RhinoReason.Mismatched, value.GetType()))
                let node = writer.CreateWriter(name)
                from named in Fin.Succ(fun(() => node.String(Case, text))())
                from written in Written(node, Item, StateShape.Of(value.GetType()), value, Live(value.GetType()))
                select written,
            (IEnumerable items, StateShape.Sequence { Element: var element }) when !Dictionary(shape.Type) =>
                from listed in Fin.Succ(toSeq(items.Cast<object>()).Strict())
                let node = writer.CreateWriter(name)
                from counted in Fin.Succ(fun(() => node.Integer32(Count, listed.Count))())
                from written in listed.Map((item, index) => Written(node, new Name(Item, index), element, item, Live(element.Type))).Traverse(static held => held).As()
                select unit,
            (_, StateShape.Sequence) => Fault.Of(RhinoReason.Unsupported, shape.Type),
            (_, StateShape.Maybe { Inner: var inner }) =>
                from held in Fin.Succ(inner.Read(s_eraser).Present(value))
                let node = writer.CreateWriter(name)
                from flagged in Fin.Succ(fun(() => node.Boolean(Present, held.IsSome))())
                from written in held.Traverse(present => Written(node, Item, inner, present, Live(inner.Type))).As()
                select unit,
        };

    private static Fin<Unit> Members(IWriter node, Seq<StateMember> members, object owner)
        => members.Traverse(member => member.Read(owner).Traverse(held => Written(node, member.Key.Identifier, member.Shape, held, Live(member.Shape.Type))).As())
            .As()
            .Map(static _ => unit);

    // --- [READS]

    internal static Option<object> Held(StateMember member, object owner)
        => member.Read(owner).Bind(value => member.Shape switch {
            StateShape.Maybe { Inner: var inner } => inner.Read(s_eraser).Present(value),
            StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence => Some(value),
        });

    private static Fin<object> Restored(IReader reader, Name name, StateShape shape, Option<ITypeAssistant> assistant)
        => shape switch {
            StateShape.Value when shape.Type.IsAssignableTo(typeof(IStorable)) => Optional<object>(reader.Storable(name)).ToFin(Fault.Of(RhinoReason.Missing, name.Label)),
            StateShape.Value => assistant.Match(
                Some: held => Fault.Unless(reader.HasItemOrNode(name), RhinoReason.Missing, name.Label)
                    .Bind(_ => Optional(held.Read(reader, name, out object made) ? made : null).ToFin(Fault.Of(RhinoReason.Unreadable, name.Label))),
                None: () => (Keyed(shape.Type).Map(keyed => Restored(reader, name, StateShape.Of(keyed.KeyType), Live(keyed.KeyType)).Bind(key => FromKey(keyed, key)))
                        || Optional(reader.FindReader(name)).Map(node => shape.Built(member => Restored(node, member.Key.Identifier, member.Shape, Live(member.Shape.Type)).ToOption())))
                    .IfNone(() => Fault.Of(RhinoReason.Unsupported, shape.Type))),
            StateShape.Choice { Items: var items } =>
                from text in Text(reader, name)
                from item in items.Find(held => string.Equals(held.Name, text, StringComparison.Ordinal)).ToFin(Fault.Of(RhinoReason.Unreadable, text))
                select item.Item,
            StateShape.Record => Node(reader, name).Bind(node => shape.Built(member => Restored(node, member.Key.Identifier, member.Shape, Live(member.Shape.Type)).ToOption())),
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
                from made in element.Read(s_eraser).Collected(shape.Type, items)
                select made,
            StateShape.Maybe { Inner: var inner } =>
                from node in Node(reader, name)
                from made in node.TryRead(Present, false)
                    ? Restored(node, Item, inner, Live(inner.Type)).Map(held => inner.Read(s_eraser).Wrapped(held))
                    : Fin.Succ(inner.Read(s_eraser).Absent)
                select made,
        };

    // --- [SHAPES]

    private static Option<ITypeAssistant> Live(Type type) => Optional(TypeAssistantServer.FindByType(type));

    private static bool Dictionary(Type type)
        => toSeq(type.GetInterfaces()).Exists(static held => held.IsConstructedGenericType
            && (held.GetGenericTypeDefinition() == typeof(IReadOnlyDictionary<,>) || held.GetGenericTypeDefinition() == typeof(IDictionary<,>)));

    private static Fin<string> Text(IReader reader, Name name) => Optional(reader.HasItem(name) ? reader.String(name) : null).ToFin(Fault.Of(RhinoReason.Missing, name.Label));

    private static Fin<IReader> Node(IReader reader, Name name) => Optional(reader.FindReader(name)).ToFin(Fault.Of(RhinoReason.Missing, name.Label));

    // --- [ERASURE]

    private sealed record Erased(
        Func<object, Option<object>> Present,
        Func<object, object> Wrapped,
        object Absent,
        Func<Type, Seq<object>, Fin<object>> Collected);

    private sealed record Eraser : IShapeReader<Erased> {
        public Erased Read<T>() where T : notnull
            => new(
                static held => held is Option<T> optional ? optional.Map(static object (value) => value) : Some(held),
                static held => Some((T)held),
                Option<T>.None,
                static (target, items) => Try.lift(() => target.IsArray
                        ? items.Map(static item => (T)item).ToArray()
                        : Activator.CreateInstance(target, [items.Map(static item => (T)item).ToArray()]))
                    .Run()
                    .Bind(made => Optional(made).ToFin(Fault.Of(RhinoReason.Unsupported, target))));
    }
}
