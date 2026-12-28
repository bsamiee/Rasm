using System.Collections;
using System.Runtime.CompilerServices;
using Grasshopper2.Data;
using Grasshopper2.Types.Assistant;
using GrasshopperIO;
using GrasshopperIO.DataBase;
using PolyType.Abstractions;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Parameters;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record KeyForm(Type KeyType, Func<object, Fin<object>> Key, Func<object, Fin<object>> FromKey);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ShapeArchive {
    private static readonly Name s_case = new("Case");
    private static readonly Name s_count = new("Count");
    private static readonly Name s_item = new("Item");
    private static readonly Name s_key = new("Key");
    private static readonly Name s_present = new("Present");
    private static readonly ConditionalWeakTable<StateShape, Format> s_formats = [];

    // --- [FORMS]

    internal static Option<KeyForm> Keyed(Type type) => FormatOf(StateShape.Of(type)).Key;

    private static Format FormatOf(StateShape shape) => s_formats.GetValue(shape, static held => held.Read(new Formatting(held)));

    internal static Seq<string> Identifiers(StateShape.Cases cases) => FormatOf(cases).Cases.Value;

    private static Option<ITypeAssistant> Assistant(StateShape shape) => shape is StateShape.Value ? Assistant(shape.Type) : None;

    private static Option<ITypeAssistant> Assistant(Type type) => Optional(TypeAssistantServer.FindByType(type)).Filter(static assistant => assistant.ZupportsReadWrite);

    private static Option<ITypeAssistant> Assistant(StateShape.Cases cases, StateShape payload) => payload.Type.IsAssignableTo(cases.Type) ? None : Assistant(payload);

    internal static Option<object> Held(StateMember member, object owner)
        => member.Held(owner).Bind(value => member.Shape is StateShape.Maybe maybe ? FormatOf(maybe.Inner).Present(value) : Some(value));

    // --- [WRITING]

    private static Fin<Unit> Written(IWriter writer, Name name, StateShape shape, object value, Option<ITypeAssistant> assistant)
        => shape switch {
            StateShape.Value when value is IStorable storable => fun(() => writer.Storable(name, storable))(),
            StateShape.Value => assistant.Map(held => Fault.Unless(held.Write(writer, name, value), RhinoReason.Unwritable, (name, shape.Type)))
                .IfNone(() => FormatOf(shape).Key.Match(
                    Some: form => form.Key(value).Bind(key => Written(writer, name, StateShape.Of(form.KeyType), key, Assistant(form.KeyType))),
                    None: Fin<Unit> () => FormatOf(shape).Members is { IsEmpty: false } members
                        ? Members(writer.CreateWriter(name), members, value)
                        : Fault.Unless(Garden.WritePear(writer.CreateWriter(name), Garden.IPear(value)), RhinoReason.Unsupported, shape.Type))),
            StateShape.Record => Members(writer.CreateWriter(name), FormatOf(shape).Members, value),
            StateShape.Choice { Items: var items } => items.Find(item => Equals(item.Item, value)).ToFin(Fault.Of(RhinoReason.Mismatched, value))
                .Map(item => fun(() => writer.String(name, item.Identifier))()),
            StateShape.Cases cases =>
                from row in cases.Unmarshal(value).ToFin(Fault.Of(RhinoReason.Mismatched, value.GetType()))
                from variant in cases.Variants.At(row.Index).ToFin(Fault.Of(RhinoReason.Mismatched, value.GetType()))
                from identifier in Identifiers(cases).At(row.Index).ToFin(Fault.Of(RhinoReason.Mismatched, value.GetType()))
                let node = writer.CreateWriter(name)
                let tagged = fun(() => node.String(s_case, identifier))()
                from written in Written(node, s_item, variant.Shape, row.Payload, Assistant(cases, variant.Shape))
                select written,
            StateShape.Sequence { Element: var element } when value is IEnumerable items =>
                Listed(writer.CreateWriter(name), toSeq(items.Cast<object>()).Strict(), element, static item => item),
            StateShape.Sequence => Fault.Of(RhinoReason.Unsupported, shape.Type),
            StateShape.Mapping map => map.Indexed.ToEntries(value).Bind(entries => {
                Option<ITypeAssistant> keys = Assistant(map.Index);
                return Listed(writer.CreateWriter(name), entries, map.Element, static entry => entry.Value,
                    (node, index, entry) => Written(node, s_key.WithIndex(index), map.Index, entry.Key, keys));
            }),
            StateShape.Maybe { Inner: var inner } => OptionalValue(writer.CreateWriter(name), inner, FormatOf(inner).Present(value)),
        };

    private static Fin<Unit> Members(IWriter node, Seq<StateMember> members, object owner)
        => members.Traverse(member => member.Held(owner).Traverse(held => Written(node, member.Key.Identifier, member.Shape, held, Assistant(member.Shape))).As())
            .As().Map(static _ => unit);

    private static Fin<Unit> Listed<T>(IWriter node, Seq<T> items, StateShape element, Func<T, object?> value, Func<IWriter, int, T, Fin<Unit>>? key = null) {
        node.Integer32(s_count, items.Count);
        Option<ITypeAssistant> assistant = Assistant(element);
        return items.Map((item, index) => (key?.Invoke(node, index, item) ?? unit)
                .Bind(_ => value(item) switch {
                    { } held => Written(node, s_item.WithIndex(index), element, held, assistant),
                    null when element is StateShape.Maybe { Inner: var inner } => OptionalValue(node.CreateWriter(s_item.WithIndex(index)), inner, None),
                    null => Fault.Of(RhinoReason.Missing, (s_item.WithIndex(index), element.Type)),
                }))
            .Traverse(static result => result).As().Map(static _ => unit);
    }

    private static Fin<Unit> OptionalValue(IWriter node, StateShape inner, Option<object> held) {
        node.Boolean(s_present, held.IsSome);
        return held.Match(Some: value => Written(node, s_item, inner, value, Assistant(inner)), None: static () => unit);
    }

    // --- [READING]

    private static Fin<object> Restored(IReader reader, Name name, StateShape shape, Option<ITypeAssistant> assistant)
        => shape switch {
            StateShape.Value when shape.Type.IsAssignableTo(typeof(IStorable)) =>
                Optional<object>(reader.Storable(name)).ToFin(Fault.Of(RhinoReason.Missing, name)),
            StateShape.Value => assistant.Map(held => Fault.Unless(reader.HasItemOrNode(name), RhinoReason.Missing, name)
                    .Bind(_ => Optional(held.Read(reader, name, out object made) ? made : null).ToFin(Fault.Of(RhinoReason.Unreadable, (name, shape.Type)))))
                .IfNone(() => FormatOf(shape).Key.Match(
                    Some: form => Restored(reader, name, StateShape.Of(form.KeyType), Assistant(form.KeyType)).Bind(form.FromKey),
                    None: () => Child(reader, name).Bind(node => FormatOf(shape).Members.IsEmpty
                        ? Optional(Garden.ReadPear(node)).Map(static pear => pear.Item).ToFin(Fault.Of(RhinoReason.Unreadable, (name, shape.Type)))
                        : shape.Read(new Building(node))))),
            StateShape.Record => Child(reader, name).Bind(node => shape.Read(new Building(node))),
            StateShape.Choice { Items: var items } =>
                from text in Field(reader, name, DataType.String, reader.String)
                from item in items.Find(held => string.Equals(held.Identifier, text, StringComparison.Ordinal)).ToFin(Fault.Of(RhinoReason.Unreadable, text))
                select item.Item,
            StateShape.Cases cases =>
                from node in Child(reader, name)
                from identifier in Field(node, s_case, DataType.String, node.String)
                from matched in Identifiers(cases).Zip(cases.Variants, static (held, variant) => (Identifier: held, variant.Shape)).Map(static (row, index) => (row.Identifier, row.Shape, Index: index))
                    .Find(row => string.Equals(row.Identifier, identifier, StringComparison.Ordinal)).ToFin(Fault.Of(RhinoReason.Unreadable, identifier))
                from payload in Restored(node, s_item, matched.Shape, Assistant(cases, matched.Shape))
                from made in cases.Marshal(matched.Index, payload).ToFin(Fault.Of(RhinoReason.Unreadable, matched.Index))
                select made,
            StateShape.Sequence { Element: var element } =>
                from node in Child(reader, name)
                from indices in Indices(node)
                let values = Assistant(element)
                from items in indices.FoldM(Seq<object>(), (items, index) => Restored(node, s_item.WithIndex(index), element, values).Map(items.Add)).As()
                from made in shape.Read(new Collecting(element, items))
                select made,
            StateShape.Mapping map =>
                from node in Child(reader, name)
                from indices in Indices(node)
                let keys = Assistant(map.Index)
                let values = Assistant(map.Element)
                from entries in indices.FoldM(Seq<(object Key, object Value)>(), (entries, index) =>
                    from key in Restored(node, s_key.WithIndex(index), map.Index, keys)
                    from value in Restored(node, s_item.WithIndex(index), map.Element, values)
                    select entries.Add((key, value))).As()
                from made in map.Indexed.FromEntries(entries)
                select made,
            StateShape.Maybe { Inner: var inner } =>
                from node in Child(reader, name)
                from present in Field(node, s_present, DataType.Boolean, node.Boolean)
                let form = FormatOf(inner)
                from value in present ? Restored(node, s_item, inner, Assistant(inner)).Map(form.Wrapped) : Fin.Succ(form.Absent)
                select value,
        };

    internal static Fin<IReader> Child(IReader reader, Name name) => Optional(reader.FindReader(name)).ToFin(Fault.Of(reader.HasItem(name) ? RhinoReason.Unreadable : RhinoReason.Missing, name));

    internal static Fin<T> Field<T>(IReader reader, Name name, DataType type, Func<Name, T> read)
        => reader.HasItem(name, type) ? read(name) : Fault.Of(reader.HasItemOrNode(name) ? RhinoReason.Unreadable : RhinoReason.Missing, (name, type));

    private static Fin<Seq<int>> Indices(IReader node)
        => Field(node, s_count, DataType.Integer32, node.Integer32)
            .Bind(count => Fault.Unless(count is >= 0 && count <= System.Array.MaxLength, RhinoReason.OutOfRange, (node.Name, count))
                .Map(_ => toSeq(Enumerable.Range(0, count))));

    private sealed record Building(IReader Node) : IShapeReader<Fin<object>> {
        public Fin<object> Read<T>() where T : notnull {
            StateShape shape = StateShape.Of<T>();
            return FormatOf(shape).Members
                .Filter(member => Node.HasItemOrNode(member.Key.Identifier))
                .Traverse(member => Restored(Node, member.Key.Identifier, member.Shape, Assistant(member.Shape))
                    .Map(value => (member.Key, value)))
                .As()
                .Map(static values => toHashMap(values))
                .Bind(values => shape.Built<T>(member => values.Find(member.Key)))
                .Map(static object (made) => made);
        }
    }

    internal static class Forms<T> where T : notnull {
        private static readonly StateShape s_shape = StateShape.Of<T>();

        internal static StoredForm<T> Stored { get; } = new(
            static (writer, name, value) => Written(writer, name, s_shape, value, Assistant()),
            static (reader, name) => Restored(reader, name, s_shape, Assistant()).Bind(static made => Conversions.Cast<T>(made, typeof(T))));

        private static Option<ITypeAssistant> Assistant()
            => ShapeArchive.Assistant(s_shape).Filter(static assistant => assistant is not DeclaredAssistant<T>);
    }

    // --- [KEYING]

    private sealed record Format(Seq<StateMember> Members, Lazy<Seq<string>> Cases, Option<KeyForm> Key,
        Func<object, Option<object>> Present, Func<object, object> Wrapped, object Absent);

    private sealed record Formatting(StateShape Shape) : IShapeReader<Format> {
        public Format Read<T>() where T : notnull
            => new(toSeq((Shape.Parameters + Shape.Stored).DistinctBy(static member => member.Key)).Strict(),
                new(() => Shape is StateShape.Cases cases ? Named(cases) : []),
                Shape.Key.Bind(static key => key.Read(new Keying<T>())),
                static held => held is Option<T> optional ? optional.Map(static object (value) => value) : Some(held),
                static held => held is T value ? Some(value) : Option<T>.None,
                Option<T>.None);

        private static Seq<string> Named(StateShape.Cases cases) {
            Seq<string> names = cases.Source is IUnionTypeShape union
                ? toSeq(union.UnionCases).Map(static held => held.Name).Strict()
                : cases.Variants.Map(static variant => variant.Shape.Type.Name).Strict();
            return names.Distinct().Count == names.Count ? names : cases.Variants.Map(static variant => variant.Shape.Type.FullName ?? variant.Shape.Type.Name).Strict();
        }
    }

    private sealed record Keying<T> : IShapeReader<Option<KeyForm>> where T : notnull {
        public Option<KeyForm> Read<TKey>() where TKey : notnull
            => StateShape.Keys<T, TKey>().Map(static form => new KeyForm(
                typeof(TKey),
                value => value is T held ? form.ToKey(held) : Fault.Of(RhinoReason.Mismatched, (value.GetType(), typeof(T))),
                key => key is TKey held ? form.FromKey(held).Map(static object (made) => made) : Fault.Of(RhinoReason.Mismatched, (key.GetType(), typeof(TKey)))));
    }

    // --- [COLLECTIONS]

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
