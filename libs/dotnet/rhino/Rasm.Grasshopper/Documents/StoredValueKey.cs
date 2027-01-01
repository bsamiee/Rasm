using System.Runtime.CompilerServices;
using Grasshopper2;
using Grasshopper2.Doc;
using GrasshopperIO.DataBase;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Storage.Documents;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StoredValueKey<T>(string Name) where T : notnull {
    private static readonly GrasshopperIO.Name s_value = new(nameof(Value));
    private static readonly ConditionalWeakTable<StoredValueKey<T>, ConditionalWeakTable<string, Fin<Envelope<T, StoredValue>>>> s_readings = [];

    public StoredForm<T> Form { get; init; } = StoredForm.Of<T>();
    public Seq<string> Formerly { get; init; }

    internal Seq<string> Names => [Name, .. Formerly];

    // --- [NODES]

    internal Fin<Envelope<T, StoredValue>> Open(Option<Node> stored)
        => stored.Match(Some: node => Form.Open(node, s_value), None: static () => new Envelope<T, StoredValue>.Absent());

    internal Fin<Node> Encode(GrasshopperIO.Name name, T value) {
        Node node = Node.Create(name);
        return Form.Write(node, s_value, value).Map(_ => node);
    }

    internal Fin<Unit> Replaceable(Option<Node> stored)
        => stored.Match(
            Some: node => StoredForm.Numbered(node, s_value).Bind(version => Fault.Unless(version <= Form.Version, RhinoReason.Unreadable, (Name, Stored: version, Current: Form.Version))),
            None: static () => unit);

    internal Fin<Option<T>> Edited(Option<Node> stored, Func<Option<T>, Fin<Option<T>>> edit)
        => Replaceable(stored).Bind(_ => Open(stored)).Bind(opened => edit(opened.Present));

    // --- [TEXT]

    internal Fin<Envelope<T, StoredValue>> Read(KeyedValues values)
        => s_readings.GetOrCreateValue(this).GetOrAdd(Text(values), static (text, key) => key.Parse(text).Bind(key.Open), this);

    private string Text(KeyedValues values) => Conversions.Unset(Names.Choose(name => Conversions.Present(values.Get(name, ""))).Head);

    private Fin<Option<Node>> Parse(string text)
        => Conversions.Present(text).Traverse(encoded => Try.lift(() => Conversions.Cast<Node>(GrasshopperIO.IO.ReadNodeFromByteArray(Convert.FromBase64String(encoded), pathHint: null), Name)).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, Name, inner: error))).As();

    internal Fin<string> Print(T value)
        => Encode(s_value, value).Bind(node => Try.lift(() => Convert.ToBase64String(GrasshopperIO.IO.WriteNodeToByteArray(node, pathHint: null))).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unwritable, Name, inner: error)));

    // --- [CUSTOM_VALUES]

    internal Fin<Unit> Replaceable(KeyedValues values) => Parse(Text(values)).Bind(Replaceable);

    internal Fin<Option<string>> Written(KeyedValues values, T value) => Replaceable(values).Bind(_ => Print(value)).Map(Some);

    internal Fin<Option<string>> Edited(KeyedValues values, Func<Option<T>, Fin<Option<T>>> edit)
        => Parse(Text(values)).Bind(stored => Edited(stored, edit)).Bind(next => next.Traverse(Print).As());

    internal Unit Apply(KeyedValues values, Option<string> next)
        => next.Match(Some: text => fun(() => values.Set(Name, text))(), None: () => Names.Filter(values.IsDefined).Iter(values.Delete));

    internal HostEvent<Unit> Changes(KeyedValues values)
        => (HostEvent.Of<KeyValueEventArgs>(handler => values.ValueChanged += handler, handler => values.ValueChanged -= handler)
            + HostEvent.Of<KeyValueEventArgs>(handler => values.ValueDeleted += handler, handler => values.ValueDeleted -= handler))
            .Choose(args => Conversions.Present(Names.Exists(name => StringComparer.InvariantCultureIgnoreCase.Equals(args.Key, name)), unit));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SettingsValues {
    private static readonly ConditionalWeakTable<SettingsFile, Lock> s_gates = [];

    extension(SettingsFile file) {

        // --- [STORED_VALUES]

        public IO<Envelope<T, StoredValue>> Read<T>(StoredValueKey<T> key) where T : notnull => Serialized(file, () => Stored(file, key).Bind(held => key.Open(held.Head)));
        public IO<Unit> Write<T>(StoredValueKey<T> key, T value) where T : notnull => Changed(file, key, held => key.Replaceable(held).Map(_ => Some(value)));
        public IO<Unit> Modify<T>(StoredValueKey<T> key, Func<Option<T>, Fin<Option<T>>> edit) where T : notnull => Changed(file, key, held => key.Edited(held, edit));
        public IO<Unit> Remove<T>(StoredValueKey<T> key) where T : notnull => file.Modify(key, static _ => Option<T>.None);

        // --- [FILE]

        public IO<Unit> Reload()
            => Serialized(file, () => {
                Node prior = file.Node;
                return Fault.Unless(file.TryLoadSettingsFromFile() || !File.Exists(file.File), RhinoReason.Unreadable, file.File)
                    .MapFail(error => StoredForm.Added(file.Node, prior).Return(error));
            });

        public IO<Unit> ReloadOnUpdate(string? name = null)
            => RhinoProcess.OnHotReload(name ?? $"{nameof(Grasshopper2)}.{Path.GetFileNameWithoutExtension(file.File)}", file.Reload());
    }

    private static GrasshopperIO.Name Address(string name) => new(Uri.EscapeDataString(name).Replace('%', '+'));

    private static Fin<Seq<Node>> Stored<T>(SettingsFile file, StoredValueKey<T> key) where T : notnull
        => Try.lift(() => key.Names.Choose(name => Optional(file.Node.FindNode(Address(name)))).Strict()).Run();

    private static IO<Unit> Changed<T>(SettingsFile file, StoredValueKey<T> key, Func<Option<Node>, Fin<Option<T>>> edit) where T : notnull
        => Serialized(file, () =>
            from held in Stored(file, key)
            from next in edit(held.Head)
            from written in next.Traverse(value => key.Encode(Address(key.Name), value)).As()
            from saved in Try.lift(() => {
                _ = Put(file.Node, key.Names, written.ToSeq());
                return Fault.Unless(file.TrySaveSettingsToFile() || Settings.SandBox, RhinoReason.Unwritable, file.File);
            }).Run().MapFail(error => Put(file.Node, key.Names, held).Return(error))
            select saved);

    private static IO<T> Serialized<T>(SettingsFile file, Func<Fin<T>> action)
        => IO.lift(() => {
            lock (s_gates.GetValue(file, static _ => new Lock())) return action();
        });

    private static Unit Put(Node node, Seq<string> names, Seq<Node> values)
        => names.Iter(name => node.RemoveNode(Address(name))).Return(values).Iter(node.AddNode);
}
