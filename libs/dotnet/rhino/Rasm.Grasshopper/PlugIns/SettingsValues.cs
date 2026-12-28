using System.Runtime.CompilerServices;
using Grasshopper2;
using GrasshopperIO.DataBase;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Storage.Documents;

namespace Rasm.Grasshopper.PlugIns;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SettingsValues {
    private static readonly ConditionalWeakTable<SettingsFile, Lock> s_gates = [];

    extension(SettingsFile file) {

        // --- [VALUES]

        public IO<Envelope<T, StoredValue>> Read<T>(StoredValueKey<T> key) where T : notnull => Serialized(file, () => Stored(file, key).Bind(held => key.Open(held.Head)));

        public IO<Unit> Write<T>(StoredValueKey<T> key, T value) where T : notnull => Changed(file, key, held => key.Replaceable(held).Map(_ => Some(value)));

        public IO<Unit> Modify<T>(StoredValueKey<T> key, Func<Option<T>, Fin<Option<T>>> edit) where T : notnull => Changed(file, key, held => key.Edited(held, edit));

        public IO<Unit> Remove<T>(StoredValueKey<T> key) where T : notnull => file.Modify(key, static _ => Option<T>.None);

        // --- [FILE]

        public IO<Unit> Reload()
            => Serialized(file, () => {
                Node prior = file.Node;
                return Fault.Unless(file.TryLoadSettingsFromFile() || !File.Exists(file.File), RhinoReason.Unreadable, file.File)
                    .MapFail(error => Restored(prior, file.Node).Return(error));
            });

        public IO<Unit> ReloadOnUpdate(string? name = null)
            => HotReload.OnUpdate(name ?? $"{nameof(Grasshopper2)}.{Path.GetFileNameWithoutExtension(file.File)}", file.Reload());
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

    private static Unit Restored(Node prior, Node current)
        => toSeq(prior.Items).Iter(current.AddItem).Return(toSeq(prior.Nodes)).Iter(current.AddNode);
}
