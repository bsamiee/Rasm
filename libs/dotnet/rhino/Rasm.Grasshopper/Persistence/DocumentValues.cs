using System.Text.Json;
using System.Text.Json.Nodes;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters.Special;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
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
    public string FullKey => $"{Namespace}:{Name}";
}

public sealed record GlobalReferences(Seq<Listen> Listens, Seq<IDocumentObject> Others);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentValues {
    private const string VersionField = "v";
    private const string DataField = "data";
    private const string BytesField = "bytes";

    // --- [TYPED]

    public static IO<Option<T>> Read<T>(Document document, DocumentValueKey<T> key) where T : notnull
        => ReadEnvelope(document, key).Map(static envelope => envelope.Present);

    public static IO<Rasm.Data.Envelope<T, JsonNode>> ReadEnvelope<T>(Document document, DocumentValueKey<T> key) where T : notnull
        => IO.lift(() =>
            from valid in Validated(key)
            let address = key.FullKey
            let values = document.CustomValues
            from envelope in !values.IsDefined(address) || values.Get(address, string.Empty) is not { Length: > 0 } raw
                ? Fin.Succ<Rasm.Data.Envelope<T, JsonNode>>(new Rasm.Data.Envelope<T, JsonNode>.Absent())
                : from parsed in ParseEnvelope(address, raw)
                  from payload in Optional(parsed.Object[DataField]).ToFin(Fault.Of(RhinoReason.Unreadable, (address, Field: DataField)))
                  from decoded in Rasm.Data.Document.Decode(
                      payload,
                      node => {
                          int needed = key.Version - parsed.Version;
                          return Fault.Unless(needed <= key.Migrations.Count, RhinoReason.Unreadable,
                                  (address, Stored: parsed.Version, Current: key.Version, Migrations: key.Migrations.Count))
                              .Bind(_ => needed is 0
                                  ? Fin.Succ(node)
                                  : key.Migrations.Skip(key.Migrations.Count - needed).FoldM(node, static (current, step) => step(current)).As())
                              .Bind(migrated => DictionaryCodec.Decoded(address, () => JsonSerializer.Deserialize(migrated, DictionaryCodec.Info<T>())));
                      },
                      parsed.Version,
                      maximum: key.Version,
                      minimum: key.MinimumVersion)
                  select decoded
            select envelope).OnMainThread;

    public static IO<Unit> Write<T>(Document document, DocumentValueKey<T> key, T value) where T : notnull
        => IO.lift(() =>
            from valid in Validated(key)
            let address = key.FullKey
            let values = document.CustomValues
            from allowed in Writable(values, address, key.Version)
            from node in Try.lift(() => JsonSerializer.SerializeToNode(value, DictionaryCodec.Info<T>())).Run()
                .MapFail(error => Fault.Of(RhinoReason.Invalid, address, inner: error))
                .Bind(held => Optional(held).ToFin(Fault.Of(RhinoReason.Invalid, address)))
            let encoded = new JsonObject { [VersionField] = key.Version, [DataField] = node }.ToJsonString(DictionaryCodec.Options)
            select fun(() => {
                values.Set(address, encoded);
                document.Modify();
            })()).OnMainThread;

    public static IO<Unit> Remove<T>(Document document, DocumentValueKey<T> key) where T : notnull
        => IO.lift(() =>
            from valid in Validated(key)
            let address = key.FullKey
            let values = document.CustomValues
            from allowed in Writable(values, address, key.Version)
            select fun(() => {
                if (values.IsDefined(address)) {
                    values.Delete(address);
                    document.Modify();
                }
            })()).OnMainThread;

    public static HostEvent<Unit> Changed<T>(Document document, DocumentValueKey<T> key) where T : notnull {
        string address = key.FullKey;
        KeyedValues values = document.CustomValues;
        return (HostEvent.Of<KeyValueEventArgs>(handler => values.ValueChanged += handler, handler => values.ValueChanged -= handler)
            + HostEvent.Of<KeyValueEventArgs>(handler => values.ValueDeleted += handler, handler => values.ValueDeleted -= handler))
            .Choose(args => Conversions.Present(StringComparer.InvariantCultureIgnoreCase.Equals(args.Key, address), unit));
    }

    // --- [BINARY]

    public static IO<Option<ReadOnlyMemory<byte>>> ReadBytes(Document document, DocumentValueKey<byte[]> key)
        => IO.lift(() =>
            from valid in Validated(key)
            let address = key.FullKey
            let values = document.CustomValues
            from result in !values.IsDefined(address) || values.Get(address, string.Empty) is not { Length: > 0 } raw
                ? Fin.Succ(Option<ReadOnlyMemory<byte>>.None)
                : from parsed in ParseEnvelope(address, raw)
                  from payload in Optional(parsed.Object[BytesField])
                      .Bind(static node => node is JsonValue value && value.TryGetValue(out string? text) ? Some(text) : None)
                      .ToFin(Fault.Of(RhinoReason.Unreadable, (address, Field: BytesField)))
                  from decoded in Rasm.Data.Document.Decode(
                      payload,
                      encoded => Try.lift(() => (ReadOnlyMemory<byte>)Convert.FromBase64String(encoded)).Run()
                          .MapFail(error => Fault.Of(RhinoReason.Unreadable, address, inner: error)),
                      parsed.Version,
                      maximum: key.Version,
                      minimum: key.MinimumVersion)
                  select decoded.Present
            select result).OnMainThread;

    public static IO<Unit> WriteBytes(Document document, DocumentValueKey<byte[]> key, ReadOnlyMemory<byte> payload)
        => IO.lift(() =>
            from valid in Validated(key)
            let address = key.FullKey
            let values = document.CustomValues
            from allowed in Writable(values, address, key.Version)
            let encoded = new JsonObject { [VersionField] = key.Version, [BytesField] = Convert.ToBase64String(payload.Span) }.ToJsonString(DictionaryCodec.Options)
            select fun(() => {
                values.Set(address, encoded);
                document.Modify();
            })()).OnMainThread;

    // --- [ENVELOPES]

    private static Fin<Unit> Validated<T>(DocumentValueKey<T> key) where T : notnull
        => Fault.Unless(
            !string.IsNullOrWhiteSpace(key.Namespace)
            && !string.IsNullOrWhiteSpace(key.Name)
            && key.MinimumVersion >= 0
            && key.Version >= key.MinimumVersion,
            RhinoReason.Invalid,
            (key.Namespace, key.Name, key.Version, key.MinimumVersion));

    private static Fin<(int Version, JsonObject Object)> ParseEnvelope(string address, string raw)
        => DictionaryCodec.Decoded(address, () => JsonNode.Parse(raw))
            .Bind(node => node is JsonObject envelope
                && envelope[VersionField] is JsonValue versionNode
                && versionNode.TryGetValue(out int version)
                ? Fin.Succ((version, envelope))
                : Fault.Of(RhinoReason.Unreadable, address));

    private static Fin<Unit> Writable(KeyedValues values, string address, int version)
        => !values.IsDefined(address) || values.Get(address, string.Empty) is not { Length: > 0 } raw
            ? unit
            : ParseEnvelope(address, raw).Bind(parsed => Fault.Unless(
                parsed.Version <= version,
                RhinoReason.Unreadable,
                (address, Stored: parsed.Version, Current: version)));
}

public static class DocumentMetadata {

    // --- [IDENTITY]

    public static IO<Guid> Hash(Document document) => IO.lift(() => document.Hash).OnMainThread;

    public static IO<string> Notes(Document document) => IO.lift(() => document.Notes ?? string.Empty).OnMainThread;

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
