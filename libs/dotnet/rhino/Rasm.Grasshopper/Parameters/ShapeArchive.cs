using System.Runtime.CompilerServices;
using Grasshopper2.Data;
using Grasshopper2.Types.Assistant;
using GrasshopperIO;
using GrasshopperIO.DataBase;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Parameters;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record KeyForm(StateShape Shape, Func<object, Fin<object>> Key, Func<object, Fin<object>> FromKey);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ShapeArchive {
    internal static class Forms<T> where T : notnull {
        private static readonly StateShape s_shape = StateShape.Of<T>();

        internal static StoredForm<T> Stored { get; } = new(
            static (writer, name, value) => Written(writer, name, s_shape, value, Assistant()),
            static (reader, name) => Restored(reader, name, s_shape, Assistant()).Bind(static made => Conversions.Cast<T>(made, typeof(T))));

        private static Option<ITypeAssistant> Assistant()
            => ShapeArchive.Assistant(s_shape).Filter(static assistant => assistant is not DeclaredAssistant<T>);
    }

    internal sealed record Format(Seq<StateMember> Members, Option<KeyForm> Key, Func<Func<StateMember, Option<object>>, Fin<object>> Build) {
        internal Fin<object> Read(IReader node)
            => Members.Filter(member => node.HasItemOrNode(member.Key.Identifier))
                .Traverse(member => Restored(node, member.Key.Identifier, member.Shape, Assistant(member.Shape)).Map(value => (member.Key, value))).As()
                .Map(static values => toHashMap(values))
                .Bind(values => Build(member => values.Find(member.Key)));
    }

    private sealed record Formatting(StateShape Shape) : IShapeReader<Format> {
        public Format Read<T>() where T : notnull
            => new(toSeq((Shape.Parameters + Shape.Stored).DistinctBy(static member => member.Key)).Strict(),
                Shape.Key.Bind(static key => key.Read(new Keying<T>())),
                member => Shape.Built<T>(member).Map(static object (made) => made));
    }

    private sealed record Keying<T> : IShapeReader<Option<KeyForm>> where T : notnull {
        public Option<KeyForm> Read<TKey>() where TKey : notnull
            => StateShape.Keys<T, TKey>().Map(static form => new KeyForm(
                StateShape.Of<TKey>(),
                value => Conversions.Cast<T>(value).Map(object (held) => form.ToKey(held)),
                key => Conversions.Cast<TKey>(key).Bind(form.FromKey).Map(static object (made) => made)));
    }

    private static readonly Name s_case = new("Case");
    private static readonly Name s_count = new("Count");
    private static readonly Name s_item = new("Item");
    private static readonly Name s_key = new("Key");
    private static readonly Name s_present = new("Present");
    private static readonly ConditionalWeakTable<StateShape, Format> s_formats = [];

    // --- [FORMS]

    internal static Format FormatOf(StateShape shape) => s_formats.GetValue(shape, static held => held.Read(new Formatting(held)));

    internal static bool IsIntegral(Type type)
        => Type.GetTypeCode(FormatOf(StateShape.Of(type)).Key.Map(static key => key.Shape.Type).IfNone(type)) is >= TypeCode.SByte and <= TypeCode.UInt64;

    private static Option<ITypeAssistant> Assistant(StateShape shape)
        => Optional(TypeAssistantServer.FindByType(shape.Type)).Filter(assistant => assistant.ZupportsReadWrite
            && (shape is StateShape.Value || (assistant is IModelParts && assistant.Type == shape.Type)));

    private static Option<ITypeAssistant> Assistant(StateShape.Cases cases, StateShape payload) => payload.Type.IsAssignableTo(cases.Type) ? None : Assistant(payload);

    internal static Option<object> Held(StateMember member, object owner)
        => member.Held(owner).Bind(value => member.Shape is StateShape.Maybe maybe ? maybe.Present(value) : Some(value));

    // --- [WRITING]

    private static Fin<Unit> Written(IWriter writer, Name name, StateShape shape, object value, Option<ITypeAssistant> assistant)
        => shape switch {
            StateShape.Value when value is IStorable storable => fun(() => writer.Storable(name, storable))(),
            _ when assistant.IsSome => Fault.Unless(assistant.Exists(held => held.Write(writer, name, value)), RhinoReason.Unwritable, (name, shape.Type)),
            StateShape.Value => FormatOf(shape).Key.Match(
                Some: form => form.Key(value).Bind(key => Written(writer, name, form.Shape, key, Assistant(form.Shape))),
                None: Fin<Unit> () => FormatOf(shape).Members is { IsEmpty: false } members
                    ? Members(writer.CreateWriter(name), members, value)
                    : Fault.Unless(Garden.WritePear(writer.CreateWriter(name), Garden.IPear(value)), RhinoReason.Unsupported, shape.Type)),
            StateShape.Record => Members(writer.CreateWriter(name), FormatOf(shape).Members, value),
            StateShape.Choice { Items: var items } => items.Find(item => Equals(item.Item, value)).ToFin(Fault.Of(RhinoReason.Mismatched, value))
                .Map(item => fun(() => writer.String(name, item.Identifier))()),
            StateShape.Cases cases =>
                from row in cases.Unmarshal(value).ToFin(Fault.Of(RhinoReason.Mismatched, value.GetType()))
                from variant in cases.Variants.At(row.Index).ToFin(Fault.Of(RhinoReason.Mismatched, value.GetType()))
                let node = writer.CreateWriter(name)
                let tagged = fun(() => node.String(s_case, variant.Identifier))()
                from written in Written(node, s_item, variant.Shape, row.Payload, Assistant(cases, variant.Shape))
                select written,
            StateShape.Sequence sequence => sequence.ToItems(value).Bind(items => Listed(writer.CreateWriter(name), items, sequence.Element, identity)),
            StateShape.Mapping map => map.ToEntries(value).Bind(entries => {
                Option<ITypeAssistant> keys = Assistant(map.Index);
                return Listed(writer.CreateWriter(name), entries, map.Element, static entry => entry.Value,
                    (node, index, entry) => Written(node, s_key.WithIndex(index), map.Index, entry.Key, keys));
            }),
            StateShape.Maybe maybe => OptionalValue(writer.CreateWriter(name), maybe.Inner, maybe.Present(value)),
        };

    private static Fin<Unit> Members(IWriter node, Seq<StateMember> members, object owner)
        => members.Traverse(member => member.Held(owner).Traverse(held => Written(node, member.Key.Identifier, member.Shape, held, Assistant(member.Shape))).As())
            .As().Map(static _ => unit);

    private static Fin<Unit> Listed<T>(IWriter node, Seq<T> items, StateShape element, Func<T, object?> value, Func<IWriter, int, T, Fin<Unit>>? key = null) {
        node.Integer32(s_count, items.Count);
        Option<ITypeAssistant> assistant = Assistant(element);
        return Calls.Each(items, (item, index) => (key?.Invoke(node, index, item) ?? unit)
                .Bind(_ => value(item) switch {
                    { } held => Written(node, s_item.WithIndex(index), element, held, assistant),
                    null when element is StateShape.Maybe { Inner: var inner } => OptionalValue(node.CreateWriter(s_item.WithIndex(index)), inner, None),
                    null => Fault.Of(RhinoReason.Missing, (s_item.WithIndex(index), element.Type)),
                })).Map(static _ => unit);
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
            _ when assistant.IsSome => Fault.Unless(reader.HasItemOrNode(name), RhinoReason.Missing, name)
                .Bind(_ => assistant.Bind(held => Optional(held.Read(reader, name, out object made) ? made : null)).ToFin(Fault.Of(RhinoReason.Unreadable, (name, shape.Type)))),
            StateShape.Value => FormatOf(shape).Key.Match(
                Some: form => Restored(reader, name, form.Shape, Assistant(form.Shape)).Bind(form.FromKey),
                None: () => Child(reader, name).Bind(node => FormatOf(shape).Members.IsEmpty
                    ? Optional(Garden.ReadPear(node)).Map(static pear => pear.Item).ToFin(Fault.Of(RhinoReason.Unreadable, (name, shape.Type)))
                    : FormatOf(shape).Read(node))),
            StateShape.Record => Child(reader, name).Bind(FormatOf(shape).Read),
            StateShape.Choice { Items: var items } =>
                from text in Field<string>(reader, name, DataType.String)
                from item in items.Find(held => string.Equals(held.Identifier, text, StringComparison.Ordinal)).ToFin(Fault.Of(RhinoReason.Unreadable, text))
                select item.Item,
            StateShape.Cases cases =>
                from node in Child(reader, name)
                from identifier in Field<string>(node, s_case, DataType.String)
                from matched in cases.Variants.Map(static (held, index) => (held.Identifier, held.Shape, Index: index))
                    .Find(row => string.Equals(row.Identifier, identifier, StringComparison.Ordinal)).ToFin(Fault.Of(RhinoReason.Unreadable, identifier))
                from payload in Restored(node, s_item, matched.Shape, Assistant(cases, matched.Shape))
                from made in cases.Marshal(matched.Index, payload).ToFin(Fault.Of(RhinoReason.Unreadable, matched.Index))
                select made,
            StateShape.Sequence sequence => Listed<object?>(reader, name, sequence.Element, static (_, read) => read).Bind(sequence.FromItems),
            StateShape.Mapping map => Listed<(object Key, object? Value)>(reader, name, map.Element, (node, read) => {
                Option<ITypeAssistant> keys = Assistant(map.Index);
                return index => from key in Restored(node, s_key.WithIndex(index), map.Index, keys)
                                from value in read(index)
                                select (key, value);
            }).Bind(map.FromEntries),
            StateShape.Maybe maybe => OptionalValue(reader, name, maybe).Bind(value => Conversions.Required(value, subject: name)),
        };

    private static Fin<Seq<T>> Listed<T>(IReader reader, Name name, StateShape element, Func<IReader, Func<int, Fin<object?>>, Func<int, Fin<T>>> rows)
        => from node in Child(reader, name)
           from count in Field<int>(node, s_count, DataType.Integer32)
           from valid in Fault.Unless(count is >= 0 && count <= System.Array.MaxLength, RhinoReason.OutOfRange, (node.Name, count))
           let assistant = Assistant(element)
           let read = rows(node, index => element is StateShape.Maybe maybe && assistant.IsNone
               ? OptionalValue(node, s_item.WithIndex(index), maybe)
               : Restored(node, s_item.WithIndex(index), element, assistant).Map(static object? (value) => value))
           from entries in toSeq(Enumerable.Range(0, count)).FoldM(Seq<T>(), (items, index) => read(index).Map(items.Add)).As()
           select entries;

    private static Fin<object?> OptionalValue(IReader reader, Name name, StateShape.Maybe maybe)
        => from node in Child(reader, name)
           from present in Field<bool>(node, s_present, DataType.Boolean)
           from value in present ? Restored(node, s_item, maybe.Inner, Assistant(maybe.Inner)).Bind(held =>
               maybe.Lifted(held).ToFin(Fault.Of(RhinoReason.Mismatched, (name, maybe.Type))).Map(static object? (wrapped) => wrapped)) : Fin.Succ(maybe.Empty())
           select value;

    internal static Fin<IReader> Child(IReader reader, Name name) => Optional(reader.FindReader(name)).ToFin(Fault.Of(reader.HasItem(name) ? RhinoReason.Unreadable : RhinoReason.Missing, name));

    internal static Fin<T> Field<T>(IReader reader, Name name, DataType type)
        => reader.FindItem(name) is { RawData: T value, Type: var actual } && actual == type
            ? value : Fault.Of(reader.HasItemOrNode(name) ? RhinoReason.Unreadable : RhinoReason.Missing, (name, type));
}
