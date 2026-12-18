using System.Collections;
using GrasshopperIO.DataBase;
using Grasshopper2.Types.Assistant;
using GrasshopperIO;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing.Properties;

namespace Rasm.Grasshopper.Data;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StoredForm<T>(Func<IWriter, Name, T, Fin<Unit>> Write, Func<IReader, Name, Fin<T>> Read);

internal sealed record KeyForm(Type KeyType, Func<object, Fin<object>> Key, Func<object, Fin<object>> FromKey);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ShapeArchive {
    private static readonly Name s_case = new("Case");
    private static readonly Name s_count = new("Count");
    private static readonly Name s_item = new("Item");
    private static readonly Name s_key = new("Key");
    private static readonly Name s_present = new("Present");
    private static readonly AtomHashMap<Type, Option<KeyForm>> s_keys = AtomHashMap<Type, Option<KeyForm>>();
    private static readonly Keying s_keying = new();
    private static readonly Eraser s_eraser = new();

    // --- [FORMS]

    public static StoredForm<T> Stored<T>() where T : notnull {
        StateShape shape = StateShape.Of<T>();
        Option<ITypeAssistant> own = Optional(TypeAssistantServer.FindByType(typeof(T))).Filter(static assistant => assistant is not Types.DeclaredAssistant<T>);
        return new(
            (writer, name, value) => Try.lift(() => Written(writer, name, shape, value, own)).Run(),
            (reader, name) => Try.lift(() => Restored(reader, name, shape, own)).Run()
                .Bind(static made => Conversions.Cast<T>(made, typeof(T))));
    }

    internal static Option<KeyForm> Keyed(Type type) => s_keys.FindOrAdd(type, () => StateShape.Of(type).Read(s_keying));

    private static Option<ITypeAssistant> Assistant(StateShape shape) => shape is StateShape.Value ? Optional(TypeAssistantServer.FindByType(shape.Type)) : None;

    internal static Option<object> Held(StateMember member, object owner)
        => member.Held(owner).Bind(value => member.Shape is StateShape.Maybe maybe ? maybe.Inner.Read(s_eraser).Present(value) : Some(value));

    // --- [WRITES]

    private static Fin<Unit> Written(IWriter writer, Name name, StateShape shape, object value, Option<ITypeAssistant> assistant)
        => shape switch {
            StateShape.Value when value is IStorable storable => fun(() => writer.Storable(name, storable))(),
            StateShape.Value => assistant.Map(held => Fault.Unless(held.Write(writer, name, value), RhinoReason.Unwritable, (name, shape.Type)))
                .IfNone(() => Keyed(shape.Type).Match(
                    Some: form => form.Key(value).Bind(key => Written(writer, name, StateShape.Of(form.KeyType), key, Optional(TypeAssistantServer.FindByType(form.KeyType)))),
                    None: Fin<Unit> () => shape.Stored.IsEmpty ? Fault.Of(RhinoReason.Unsupported, shape.Type) : Members(writer.CreateWriter(name), shape.Stored, value))),
            StateShape.Record => Members(writer.CreateWriter(name), shape.Stored, value),
            StateShape.Choice { Items: var items } => items.Find(item => Equals(item.Item, value)).ToFin(Fault.Of(RhinoReason.Mismatched, value))
                .Map(item => fun(() => writer.String(name, item.Identifier))()),
            StateShape.Cases cases =>
                from row in cases.Unmarshal(value).ToFin(Fault.Of(RhinoReason.Mismatched, value.GetType()))
                from variant in cases.Variants.At(row.Index).ToFin(Fault.Of(RhinoReason.Mismatched, value.GetType()))
                let node = writer.CreateWriter(name)
                let tagged = cases.Source is PolyType.Abstractions.IUnionTypeShape union
                    ? fun(() => node.String(s_case, union.UnionCases[row.Index].Name))()
                    : fun(() => node.Type(s_case, variant.Shape.Type))()
                from written in Written(node, s_item, variant.Shape, row.Payload, Assistant(variant.Shape))
                select written,
            StateShape.Sequence { Element: var element } when value is IEnumerable items =>
                Listed(writer.CreateWriter(name), toSeq(items.Cast<object>()).Strict(), element, static item => item),
            StateShape.Sequence => Fault.Of(RhinoReason.Unsupported, shape.Type),
            StateShape.Mapping map => map.Indexed.ToEntries(value).Bind(entries => {
                Option<ITypeAssistant> keys = Assistant(map.Index);
                return Listed(writer.CreateWriter(name), entries, map.Element, static entry => entry.Value,
                    (node, index, entry) => Written(node, s_key.WithIndex(index), map.Index, entry.Key, keys));
            }),
            StateShape.Maybe { Inner: var inner } => OptionalValue(writer.CreateWriter(name), inner, inner.Read(s_eraser).Present(value)),
        };

    private static Fin<Unit> Members(IWriter node, Seq<StateMember> members, object owner)
        => members.Traverse(member => member.Held(owner).Traverse(held => Written(node, member.Key.Identifier, member.Shape, held, Assistant(member.Shape))).As())
            .As().Map(static _ => unit);

    private static Fin<Unit> Listed<T>(IWriter node, Seq<T> items, StateShape element, Func<T, object?> value, Func<IWriter, int, T, Fin<Unit>>? key = null) {
        node.Integer32(s_count, items.Count);
        Option<ITypeAssistant> assistant = Assistant(element);
        return items.Map((item, index) => (key?.Invoke(node, index, item) ?? unit)
                .Bind(_ => (element, value(item)) switch {
                    (StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe, { } held)
                        => Written(node, s_item.WithIndex(index), element, held, assistant),
                    (StateShape.Maybe { Inner: var inner }, null) => OptionalValue(node.CreateWriter(s_item.WithIndex(index)), inner, None),
                    (StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping, null)
                        => Fault.Of(RhinoReason.Missing, (s_item.WithIndex(index), element.Type)),
                }))
            .Traverse(static result => result).As().Map(static _ => unit);
    }

    private static Fin<Unit> OptionalValue(IWriter node, StateShape inner, Option<object> held) {
        node.Boolean(s_present, held.IsSome);
        return held.Match(Some: value => Written(node, s_item, inner, value, Assistant(inner)), None: static () => unit);
    }

    // --- [READS]

    private static Fin<object> Restored(IReader reader, Name name, StateShape shape, Option<ITypeAssistant> assistant)
        => shape switch {
            StateShape.Value when shape.Type.IsAssignableTo(typeof(IStorable)) =>
                Optional<object>(reader.Storable(name)).ToFin(Fault.Of(RhinoReason.Missing, name)),
            StateShape.Value => assistant.Map(held => Fault.Unless(reader.HasItemOrNode(name), RhinoReason.Missing, name)
                    .Bind(_ => Optional(held.Read(reader, name, out object made) ? made : null).ToFin(Fault.Of(RhinoReason.Unreadable, (name, shape.Type)))))
                .IfNone(() => Keyed(shape.Type).Match(
                    Some: form => Restored(reader, name, StateShape.Of(form.KeyType), Optional(TypeAssistantServer.FindByType(form.KeyType))).Bind(form.FromKey),
                    None: Fin<object> () => shape.Stored.IsEmpty ? Fault.Of(RhinoReason.Unsupported, shape.Type) : Node(reader, name).Bind(node => shape.Read(new Building(node))))),
            StateShape.Record => Node(reader, name).Bind(node => shape.Read(new Building(node))),
            StateShape.Choice { Items: var items } =>
                from text in Field(reader, name, DataType.String, reader.String)
                from item in items.Find(held => string.Equals(held.Identifier, text, StringComparison.Ordinal)).ToFin(Fault.Of(RhinoReason.Unreadable, text))
                select item.Item,
            StateShape.Cases cases =>
                from node in Node(reader, name)
                from matched in cases.Source is PolyType.Abstractions.IUnionTypeShape union
                    ? Field(node, s_case, DataType.String, node.String).Bind(identifier => toSeq(union.UnionCases)
                        .Find(held => string.Equals(held.Name, identifier, StringComparison.Ordinal))
                        .Bind(held => cases.Variants.At(held.Index).Map(variant => (held.Index, Variant: variant)))
                        .ToFin(Fault.Of(RhinoReason.Unreadable, identifier)))
                    : Field(node, s_case, DataType.String, node.Type).Bind(type => cases.Variants.Map(static (variant, index) => (Index: index, Variant: variant))
                        .Find(held => held.Variant.Shape.Type == type)
                        .ToFin(Fault.Of(RhinoReason.Unreadable, type ?? (object)s_case)))
                from payload in Restored(node, s_item, matched.Variant.Shape, Assistant(matched.Variant.Shape))
                from made in cases.Marshal(matched.Index, payload).ToFin(Fault.Of(RhinoReason.Unreadable, matched.Index))
                select made,
            StateShape.Sequence { Element: var element } =>
                from node in Node(reader, name)
                from indices in Indices(node)
                let values = Assistant(element)
                from items in indices.Traverse(index => Restored(node, s_item.WithIndex(index), element, values)).As()
                from made in shape.Read(new Collecting(element, items))
                select made,
            StateShape.Mapping map =>
                from node in Node(reader, name)
                from indices in Indices(node)
                let keys = Assistant(map.Index)
                let values = Assistant(map.Element)
                from entries in indices.Traverse(index =>
                    (Restored(node, s_key.WithIndex(index), map.Index, keys), Restored(node, s_item.WithIndex(index), map.Element, values))
                        .Apply(static (key, value) => (Key: key, Value: value)).As()).As()
                from made in map.Indexed.FromEntries(entries)
                select made,
            StateShape.Maybe { Inner: var inner } =>
                from node in Node(reader, name)
                from present in Field(node, s_present, DataType.Boolean, node.Boolean)
                let form = inner.Read(s_eraser)
                from value in present ? Restored(node, s_item, inner, Assistant(inner)).Map(form.Wrapped) : Fin.Succ(form.Absent)
                select value,
        };

    private static Fin<IReader> Node(IReader reader, Name name) => Optional(reader.FindReader(name)).ToFin(Fault.Of(reader.HasItem(name) ? RhinoReason.Unreadable : RhinoReason.Missing, name));

    private static Fin<T> Field<T>(IReader reader, Name name, DataType type, Func<Name, T> read)
        => reader.HasItem(name, type) ? read(name) : Fault.Of(reader.HasItemOrNode(name) ? RhinoReason.Unreadable : RhinoReason.Missing, (name, type));

    private static Fin<Seq<int>> Indices(IReader node)
        => Field(node, s_count, DataType.Integer32, node.Integer32)
            .Bind(count => Fault.Unless(count >= 0, RhinoReason.OutOfRange, (node.Name, count)).Map(_ => toSeq(Enumerable.Range(0, count))));

    private sealed record Building(IReader Node) : IShapeReader<Fin<object>> {
        public Fin<object> Read<T>() where T : notnull {
            StateShape shape = StateShape.Of<T>();
            return toSeq((shape.Parameters + shape.Stored).DistinctBy(static member => member.Key))
                .Filter(member => Node.HasItemOrNode(member.Key.Identifier))
                .Traverse(member => Restored(Node, member.Key.Identifier, member.Shape, Assistant(member.Shape))
                    .Map(value => (member.Key, value)))
                .As()
                .Map(static values => toHashMap(values))
                .Bind(values => shape.Built<T>(member => values.Find(member.Key)))
                .Map(static object (made) => made);
        }
    }

    // --- [KEYING]

    private sealed record Keying : IShapeReader<Option<KeyForm>> {
        public Option<KeyForm> Read<T>() where T : notnull => StateShape.Of<T>().Key.Bind(static key => key.Read(new Keying<T>()));
    }

    private sealed record Keying<T> : IShapeReader<Option<KeyForm>> where T : notnull {
        public Option<KeyForm> Read<TKey>() where TKey : notnull
            => StateShape.Keys<T, TKey>().Map(static form => new KeyForm(
                typeof(TKey),
                value => value is T held ? form.ToKey(held) : Fault.Of(RhinoReason.Mismatched, (value.GetType(), typeof(T))),
                key => key is TKey held ? form.FromKey(held).Map(static object (made) => made) : Fault.Of(RhinoReason.Mismatched, (key.GetType(), typeof(TKey)))));
    }

    // --- [ERASURE]

    private sealed record Erased(Func<object, Option<object>> Present, Func<object, object> Wrapped, object Absent);

    private sealed record Eraser : IShapeReader<Erased> {
        public Erased Read<T>() where T : notnull
            => new(
                static held => held is Option<T> optional ? optional.Map(static object (value) => value) : Some(held),
                static held => held is T value ? Some(value) : Option<T>.None,
                Option<T>.None);
    }

    private sealed record Collecting(StateShape Element, Seq<object> Items) : IShapeReader<Fin<object>> {
        public Fin<object> Read<TCollection>() where TCollection : notnull => Element.Read(new Gathering<TCollection>(Items));
    }

    private sealed record Gathering<TCollection>(Seq<object> Items) : IShapeReader<Fin<object>> where TCollection : notnull {
        public Fin<object> Read<TElement>() where TElement : notnull
            => from make in StateShape.Collection<TCollection, TElement>().Bind(static form => form.Made).ToFin(Fault.Of(RhinoReason.Unsupported, typeof(TCollection)))
               from items in Items.Traverse(static item => item is TElement held ? Fin.Succ(held) : Fault.Of(RhinoReason.Mismatched, (item.GetType(), typeof(TElement)))).As()
               select (object)make(items);
    }
}
