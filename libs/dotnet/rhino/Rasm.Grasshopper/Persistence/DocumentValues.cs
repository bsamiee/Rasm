using System.Text.Json.Nodes;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters.Special;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Persistence;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DocumentValueKey<T>(
    string Namespace,
    string Name,
    int Version,
    int MinimumVersion = 0,
    Seq<Func<JsonNode, Fin<JsonNode>>> Migrations = default) where T : notnull {
    public string FullKey => $"{Uri.EscapeDataString(Namespace)}:{Uri.EscapeDataString(Name)}";

    internal Fin<StoredJson> Open(Document document)
        => !string.IsNullOrWhiteSpace(Namespace) && !string.IsNullOrWhiteSpace(Name)
            ? StoredJson.Open(FullKey, Version, MinimumVersion, name => document.CustomValues.Get(name, ""))
            : Fault.Of(RhinoReason.Invalid, (Namespace, Name));
}

public sealed record GlobalReferences(Seq<Listen> Listens, Seq<IDocumentObject> Others);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentValues {
    public static IO<Option<T>> Read<T>(Document document, DocumentValueKey<T> key) where T : notnull
        => ReadEnvelope(document, key).Map(static envelope => envelope.Present);

    public static IO<Rasm.Storage.Documents.Envelope<T, JsonNode>> ReadEnvelope<T>(Document document, DocumentValueKey<T> key) where T : notnull
        => IO.lift(() => key.Open(document).Bind(format => format.Read<T>(key.Migrations))).OnMainThread;

    public static IO<Unit> Write<T>(Document document, DocumentValueKey<T> key, T value) where T : notnull
        => Change(document, key, format => format.Encode(value).Map(Some));

    public static IO<Unit> Modify<T>(Document document, DocumentValueKey<T> key, Func<Option<T>, Fin<Option<T>>> edit) where T : notnull
        => Change(document, key, format => format.Modified(key.Migrations, edit));

    public static IO<Option<ReadOnlyMemory<byte>>> ReadBytes(Document document, DocumentValueKey<byte[]> key)
        => ReadBytesEnvelope(document, key).Map(static envelope => envelope.Present);

    public static IO<Rasm.Storage.Documents.Envelope<ReadOnlyMemory<byte>, JsonNode>> ReadBytesEnvelope(Document document, DocumentValueKey<byte[]> key)
        => IO.lift(() => key.Open(document).Bind(static format => format.Bytes)).OnMainThread;

    public static IO<Unit> WriteBytes(Document document, DocumentValueKey<byte[]> key, ReadOnlyMemory<byte> payload)
        => Change(document, key, format => format.EncodeBytes(payload).Map(Some));

    public static IO<Unit> Remove<T>(Document document, DocumentValueKey<T> key) where T : notnull
        => Change(document, key, static _ => Option<string>.None);

    public static HostEvent<Unit> Changed<T>(Document document, DocumentValueKey<T> key) where T : notnull
        => Changed(document.CustomValues, key.FullKey);

    public static HostEvent<Unit> Changed(KeyedValues values, string address)
        => (HostEvent.Of<KeyValueEventArgs>(handler => values.ValueChanged += handler, handler => values.ValueChanged -= handler)
            + HostEvent.Of<KeyValueEventArgs>(handler => values.ValueDeleted += handler, handler => values.ValueDeleted -= handler))
            .Choose(args => Conversions.Present(StringComparer.InvariantCultureIgnoreCase.Equals(args.Key, address), unit));

    private static IO<Unit> Change<T>(Document document, DocumentValueKey<T> key, Func<StoredJson, Fin<Option<string>>> edit) where T : notnull
        => IO.lift(() =>
            from format in key.Open(document)
            from encoded in format.Changed(edit)
            let values = document.CustomValues
            let changed = encoded.Match(Some: text => !StringComparer.Ordinal.Equals(format.Raw, text), None: () => values.IsDefined(format.Address))
            select Conversions.Present(changed, encoded).Iter(next => {
                _ = next.Match(Some: text => values.Set(format.Address, text), None: () => values.Delete(format.Address));
                document.Modify();
            })).OnMainThread;
}

public static class DocumentMetadata {

    // --- [IDENTITY]

    public static IO<Guid> Hash(Document document) => IO.lift(() => document.Hash).OnMainThread;

    public static IO<string> Notes(Document document) => IO.lift(() => document.Notes ?? "").OnMainThread;

    public static IO<Unit> SetNotes(Document document, string notes)
        => IO.lift(() => {
            document.Notes = notes;
            document.Modify();
        }).OnMainThread;

    // --- [DEPENDENCIES]

    public static IO<bool> HasDependencies(Document document) => IO.lift(() => document.Dependencies.HasDependencies).OnMainThread;

    public static IO<DependencyGraph> Dependencies(Document document) => IO.lift(env => document.Dependencies.CreateGraph(env.Token)).OnMainThread;

    public static IO<Seq<string>> DataFileSources(FilePath file) => IO.lift(() => toSeq(DocumentDependencies.DataFileSources(file.To())).Strict());

    public static IO<DependencyData> ResolveDependency(Document document, IDocumentObject origin, Solution solution, FilePath file, string name)
        => IO.lift(() => Try.lift(() => document.Dependencies.ResolveDependency(origin, solution, file.To(), name)).Run()
            .MapFail(error => error.HasException<DependencyNotFoundException>()
                ? Fault.Of(RhinoReason.Missing, (file, name), inner: error)
                : Fault.Of(RhinoReason.Unreadable, (file, name), inner: error))).OnMainThread;

    public static Seq<string> DependencySources(DependencyGraph graph, FilePath target) => toSeq(graph.AllSources(target.To())).Strict();

    public static Seq<string> DependencyTargets(DependencyGraph graph, FilePath source) => toSeq(graph.AllTargets(source.To())).Strict();

    public static bool ConnectDependency(DependencyGraph graph, FilePath source, FilePath target) => graph.Connect(source.To(), target.To());

    public static IO<Unit> ShowDependencyGraph(DependencyGraph graph, FilePath origin, Document document)
        => IO.lift(() => {
            graph.ShowGraphInWindow(origin.To(), document);
        }).OnMainThread;

    // --- [GLOBALS]

    public static IO<Seq<Shout>> Shouts(Document document) => IO.lift(() => toSeq(document.Globals.Shouts).Strict()).OnMainThread;

    public static IO<Seq<Shout>> FindShouts(Document document, string search) => IO.lift(() => toSeq(document.Globals.FindShouts(search)).Strict()).OnMainThread;

    public static IO<GlobalReferences> FindReferences(Document document, Shout shout)
        => IO.lift(() => {
            document.Globals.FindReferences(shout, out Listen[] listens, out IDocumentObject[] others);
            return new GlobalReferences(toSeq(listens).Strict(), toSeq(others).Strict());
        }).OnMainThread;

    public static bool MatchesShout(string search, Shout shout) => GlobalServer.IsMatch(search, shout);

    public static IO<Option<ITree>> ResolveGlobal(Document document, string search, IDocumentObject caller, Solution solution, CallStack callStack)
        => IO.lift(() => Optional(document.Globals.Resolve(search, caller, solution, callStack))).OnMainThread;
}
