using System.Collections;
using System.Collections.Generic;
using Grasshopper2.Types.Assistant;
using GrasshopperIO;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing.Properties;

namespace Rasm.Grasshopper.Data;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record StoredForm<T>(Func<IWriter, Name, T, Fin<Unit>> Write, Func<IReader, Name, Fin<T>> Read);

internal sealed record KeyForm(Type Type, Type KeyType, Func<object, Fin<object>> Key, Func<object, Fin<object>> FromKey);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ShapeArchive {
    private const string Case = "Case";
    private const string Count = "Count";
    private const string Item = "Item";
    private const string Key = "Key";
    private const string Present = "Present";
    private static readonly Eraser s_eraser = new();
    private static readonly Keying s_keying = new();

    // --- [FORMS]

    public static StoredForm<T> Stored<T>() where T : notnull {
        Option<ITypeAssistant> own = Live(typeof(T));
        return new(
            (writer, name, value) => Written(writer, name, StateShape.Of<T>(), value, own),
            (reader, name) => Restored(reader, name, StateShape.Of<T>(), own).Bind(static made => Conversions.Cast<T>(made, typeof(T))));
    }

    // --- [KEYS]

    internal static Option<KeyForm> Keyed(Type type) => StateShape.Of(type).Read(s_keying);

    // --- [WRITES]

    private static Fin<Unit> Written(IWriter writer, Name name, StateShape shape, object value, Option<ITypeAssistant> assistant)
        => (value, shape) switch {
            (IStorable storable, StateShape.Value) => fun(() => writer.Storable(name, storable))(),
            (_, StateShape.Value) => assistant.Match(
                Some: held => Fault.Unless(held.Write(writer, name, value), RhinoReason.Unwritable, shape.Type),
                None: () => Keyed(shape.Type).Map(keyed => keyed.Key(value).Bind(key => Written(writer, name, StateShape.Of(keyed.KeyType), key, Live(keyed.KeyType))))
                    .IfNone(() => shape.Stored.IsEmpty switch {
                        true => Fault.Of(RhinoReason.Unsupported, shape.Type),
                        false => Members(writer.CreateWriter(name), shape.Stored, value),
                    })),
            (_, StateShape.Choice) => shape.Named(value).ToFin(Fault.Of(RhinoReason.Mismatched, value)).Map(text => fun(() => writer.String(name, text))()),
            (_, StateShape.Record) => Members(writer.CreateWriter(name), shape.Stored, value),
            (_, StateShape.Cases cases) =>
                from row in cases.Unmarshal(value).ToFin(Fault.Of(RhinoReason.Mismatched, value.GetType()))
                from variant in cases.Variants.At(row.Index).ToFin(Fault.Of(RhinoReason.Mismatched, value.GetType()))
                let node = writer.CreateWriter(name)
                from named in Fin.Succ(fun(() => node.String(Case, variant.Name))())
                from written in Written(node, Item, variant.Shape, row.Payload, Live(variant.Shape.Type))
                select written,
            (IEnumerable items, StateShape.Sequence { Element: var element }) =>
                from listed in Fin.Succ(toSeq(items.Cast<object>()).Strict())
                let node = writer.CreateWriter(name)
                from counted in Fin.Succ(fun(() => node.Integer32(Count, listed.Count))())
                from written in listed.Map((item, index) => Written(node, new Name(Item, index), element, item, Live(element.Type))).Traverse(static held => held).As()
                select unit,
            (_, StateShape.Sequence) => Fault.Of(RhinoReason.Unsupported, shape.Type),
            (_, StateShape.Dictionary { Index: var index, Element: var element, Indexed: var indexed }) =>
                from entries in indexed.ToEntries(value)
                let node = writer.CreateWriter(name)
                from counted in Fin.Succ(fun(() => node.Integer32(Count, entries.Count))())
                from written in entries
                    .Map((entry, at) => Written(node, new Name(Key, at), index, entry.Key, Live(index.Type)).Bind(_ => Written(node, new Name(Item, at), element, entry.Value, Live(element.Type))))
                    .Traverse(static held => held)
                    .As()
                select unit,
            (_, StateShape.Maybe { Inner: var inner }) =>
                from held in Fin.Succ(inner.Read(s_eraser).Present(value))
                let node = writer.CreateWriter(name)
                from flagged in Fin.Succ(fun(() => node.Boolean(Present, held.IsSome))())
                from written in held.Traverse(present => Written(node, Item, inner, present, Live(inner.Type))).As()
                select unit,
        };

    private static Fin<Unit> Members(IWriter node, Seq<StateMember> members, object owner)
        => members.Traverse(member => member.Held(owner).Traverse(held => Written(node, member.Key.Identifier, member.Shape, held, Live(member.Shape.Type))).As())
            .As()
            .Map(static _ => unit);

    // --- [READS]

    internal static Option<object> Held(StateMember member, object owner)
        => member.Held(owner).Bind(value => member.Shape switch {
            StateShape.Maybe { Inner: var inner } => inner.Read(s_eraser).Present(value),
            StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Dictionary => Some(value),
        });

    private static Fin<object> Restored(IReader reader, Name name, StateShape shape, Option<ITypeAssistant> assistant)
        => shape switch {
            StateShape.Value when shape.Type.IsAssignableTo(typeof(IStorable)) => Optional<object>(reader.Storable(name)).ToFin(Fault.Of(RhinoReason.Missing, name.Label)),
            StateShape.Value => assistant.Match(
                Some: held => Fault.Unless(reader.HasItemOrNode(name), RhinoReason.Missing, name.Label)
                    .Bind(_ => Optional(held.Read(reader, name, out object made) ? made : null).ToFin(Fault.Of(RhinoReason.Unreadable, name.Label))),
                None: () => (Keyed(shape.Type).Map(keyed => Restored(reader, name, StateShape.Of(keyed.KeyType), Live(keyed.KeyType)).Bind(keyed.FromKey))
                        || Optional(reader.FindReader(name)).Map(node => shape.Read(new Building(node))))
                    .IfNone(() => Fault.Of(RhinoReason.Unsupported, shape.Type))),
            StateShape.Choice { Items: var items } =>
                from text in Text(reader, name)
                from item in items.Find(held => string.Equals(held.Name, text, StringComparison.Ordinal)).ToFin(Fault.Of(RhinoReason.Unreadable, text))
                select item.Item,
            StateShape.Record => Node(reader, name).Bind(node => shape.Read(new Building(node))),
            StateShape.Cases cases =>
                from node in Node(reader, name)
                from text in Text(node, Case)
                from variant in cases.Variants
                    .Map(static (held, index) => (held.Name, held.Shape, Index: index))
                    .Find(held => string.Equals(held.Name, text, StringComparison.Ordinal))
                    .ToFin(Fault.Of(RhinoReason.Unreadable, text))
                from payload in Restored(node, Item, variant.Shape, Live(variant.Shape.Type))
                from made in cases.Marshal(variant.Index, payload).ToFin(Fault.Of(RhinoReason.Unreadable, text))
                select made,
            StateShape.Sequence { Element: var element } =>
                from node in Node(reader, name)
                from items in toSeq(Enumerable.Range(0, node.TryRead(Count, 0)))
                    .Traverse(index => Restored(node, new Name(Item, index), element, Live(element.Type)))
                    .As()
                from made in shape.Read(new Collecting(element, items))
                select made,
            StateShape.Dictionary { Index: var index, Element: var element, Indexed: var indexed } =>
                from node in Node(reader, name)
                from entries in toSeq(Enumerable.Range(0, node.TryRead(Count, 0)))
                    .Traverse(at => (Restored(node, new Name(Key, at), index, Live(index.Type)), Restored(node, new Name(Item, at), element, Live(element.Type)))
                        .Apply(static (key, value) => (Key: key, Value: value))
                        .As())
                    .As()
                from made in indexed.FromEntries(entries)
                select made,
            StateShape.Maybe { Inner: var inner } =>
                Node(reader, name).Bind(Fin<object> (node) => node.TryRead(Present, valueIfMissing: false) switch {
                    true => Restored(node, Item, inner, Live(inner.Type)).Map(held => inner.Read(s_eraser).Wrapped(held)),
                    false => inner.Read(s_eraser).Absent,
                }),
        };

    // --- [SHAPES]

    private static Option<ITypeAssistant> Live(Type type) => Optional(TypeAssistantServer.FindByType(type));

    private static Fin<string> Text(IReader reader, Name name) => Optional(reader.HasItem(name) ? reader.String(name) : null).ToFin(Fault.Of(RhinoReason.Missing, name.Label));

    private static Fin<IReader> Node(IReader reader, Name name) => Optional(reader.FindReader(name)).ToFin(Fault.Of(RhinoReason.Missing, name.Label));

    // --- [KEYING]

    private sealed record Building(IReader Node) : IShapeReader<Fin<object>> {
        public Fin<object> Read<T>() where T : notnull
            => StateShape.Of<T>().Built<T>(member => Restored(Node, member.Key.Identifier, member.Shape, Live(member.Shape.Type)).ToOption()).Map(static object (made) => made);
    }

    private sealed record Keying : IShapeReader<Option<KeyForm>> {
        public Option<KeyForm> Read<T>() where T : notnull => StateShape.Of<T>().Key.Bind(static key => key.Read(new Keying<T>()));
    }

    private sealed record Keying<T> : IShapeReader<Option<KeyForm>> where T : notnull {
        public Option<KeyForm> Read<TKey>() where TKey : notnull
            => StateShape.Keys<T, TKey>().Map(static form => new KeyForm(
                typeof(T),
                typeof(TKey),
                value => value is T held ? Fin.Succ<object>(form.ToKey(held)) : Fault.Of(RhinoReason.Mismatched, (value.GetType(), typeof(T))),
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
