using System.Runtime.CompilerServices;
using GrasshopperIO.DataBase;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StoredValueKey<T>(string Name) where T : notnull {
    private sealed record Reading(StoredForm<T> Form, Fin<Storage.Documents.Envelope<T, StoredValue>> Opened);

    private static readonly GrasshopperIO.Name s_value = new(nameof(Value));
    private static readonly ConditionalWeakTable<string, Reading> s_readings = [];

    public StoredForm<T> Form { get; init; } = StoredForm.Of<T>();
    public Seq<string> Formerly { get; init; }

    internal Seq<string> Names => [Name, .. Formerly];

    // --- [NODES]

    internal Fin<Storage.Documents.Envelope<T, StoredValue>> Open(Option<Node> stored)
        => stored.Match(Some: node => Form.Open(node, s_value), None: static () => new Storage.Documents.Envelope<T, StoredValue>.Absent());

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

    internal Fin<Storage.Documents.Envelope<T, StoredValue>> Read(string text)
        => s_readings.TryGetValue(text, out Reading? held) && ReferenceEquals(held.Form, Form) ? held.Opened : Kept(text, Parse(text).Bind(Open));

    private Fin<Storage.Documents.Envelope<T, StoredValue>> Kept(string text, Fin<Storage.Documents.Envelope<T, StoredValue>> opened) {
        s_readings.AddOrUpdate(text, new(Form, opened));
        return opened;
    }

    internal Fin<Option<Node>> Parse(string text)
        => Conversions.Present(text).Traverse(encoded => Try.lift(() => Conversions.Cast<Node>(GrasshopperIO.IO.ReadNodeFromByteArray(Convert.FromBase64String(encoded), null), Name)).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, Name, inner: error))).As();

    internal Fin<string> Print(T value) => Encode(s_value, value).Map(static node => Convert.ToBase64String(GrasshopperIO.IO.WriteNodeToByteArray(node, null)));
}
