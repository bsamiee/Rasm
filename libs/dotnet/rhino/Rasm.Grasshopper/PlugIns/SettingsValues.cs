using System.Runtime.CompilerServices;
using System.Text.Json.Nodes;
using Grasshopper2;
using GrasshopperIO.DataBase;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Storage.Documents;

namespace Rasm.Grasshopper.PlugIns;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SettingsValues {
    private static readonly ConditionalWeakTable<SettingsFile, Lock> s_gates = [];

    extension(SettingsFile file) {

        // --- [VALUES]

        public IO<Envelope<T, JsonNode>> Read<T>(DocumentValueKey<T> key) where T : notnull
            => Serialized(file, () => Stored(file, key).Bind(format => format.Read<T>(key.Migrations)));

        public IO<Unit> Write<T>(DocumentValueKey<T> key, T value) where T : notnull => Changed(file, key, format => format.Encode(value).Map(Some));

        public IO<Unit> Modify<T>(DocumentValueKey<T> key, Func<Option<T>, Fin<Option<T>>> edit) where T : notnull
            => Changed(file, key, format => format.Modified(key.Migrations, edit));

        public IO<Unit> Remove<T>(DocumentValueKey<T> key) where T : notnull => Changed(file, key, static _ => Option<string>.None);

        // --- [FILE]

        public IO<Unit> Reload()
            => Serialized(file, () => {
                Node prior = file.Node;
                return Fault.Unless(file.TryLoadSettingsFromFile() || !File.Exists(file.File), RhinoReason.Unreadable, file.File)
                    .MapFail(error => Restored(prior, file.Node).Return(error));
            });

        public IO<Unit> ReloadSoftly(string? name = null)
            => PlugInReload.RegisterSoft(new SoftReloadStep(name ?? $"{nameof(Grasshopper2)}.{Path.GetFileNameWithoutExtension(file.File)}", file.Reload()));
    }

    private static Fin<StoredJson> Stored<T>(SettingsFile file, DocumentValueKey<T> key) where T : notnull
        => StoredJson.Open(key.FullKey.Replace('%', '+'), key.Version, key.MinimumVersion, name => file.Get(name, ""));

    private static IO<Unit> Changed<T>(SettingsFile file, DocumentValueKey<T> key, Func<StoredJson, Fin<Option<string>>> edit) where T : notnull
        => Serialized(file, () =>
            from format in Stored(file, key)
            from next in format.Changed(edit)
            let prior = Optional(file.Node.FindItem(format.Address))
            from saved in Try.lift(() => {
                _ = Put(file.Node, format.Address, next.Map(static Value (text) => text));
                return Fault.Unless(file.TrySaveSettingsToFile() || Settings.SandBox, RhinoReason.Unwritable, file.File);
            }).Run().MapFail(error => Put(file.Node, format.Address, prior).Return(error))
            select saved);

    private static IO<T> Serialized<T>(SettingsFile file, Func<Fin<T>> action)
        => IO.lift(() => {
            lock (s_gates.GetValue(file, static _ => new Lock())) return action();
        });

    private static Unit Put(Node node, string address, Option<Value> value)
        => value.Match(Some: item => node.ReplaceItem(new Item(address, item)), None: () => node.RemoveItem(address));

    private static Unit Restored(Node prior, Node current)
        => toSeq(prior.Items).Iter(current.AddItem).Return(toSeq(prior.Nodes)).Iter(current.AddNode);
}
