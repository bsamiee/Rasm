using System.Text.Json;
using System.Text.Json.Nodes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum FrameReadPolicy {
    None = 0,
    Open = 1 << 0,
    New = 1 << 1,
    Import = 1 << 2,
    Insert = 1 << 3,
    Reference = 1 << 4,
    Worksession = 1 << 5,
    Default = Open | New,
}

[Flags]
public enum FrameWritePolicy {
    None = 0,
    Normal = 1 << 0,
    Autosave = 1 << 1,
    Clipboard = 1 << 2,
    Template = 1 << 3,
    SelectedOnly = 1 << 4,
    Default = Normal | Autosave,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ArchiveDiagnostic(uint TypeCode, int Major, int Minor, long Position, string Dump, Error Cause);

public abstract record ChunkFrame(uint TypeCode) {
    public FrameReadPolicy ReadPolicy { get; init; } = FrameReadPolicy.Default;

    public FrameWritePolicy WritePolicy { get; init; } = FrameWritePolicy.Default;

    public static ChunkFrame<T> From<T>(ArchiveFrame<T> frame) where T : notnull, IEquatable<T>
        => new(frame.TypeCode, frame.Codec, frame.Default, frame.Held, frame.Restore);

    internal bool MatchesRead(FileReadOptions options)
        => (options.OpenMode && ReadPolicy.HasFlag(FrameReadPolicy.Open))
            || (options.NewMode && ReadPolicy.HasFlag(FrameReadPolicy.New))
            || (options.ImportMode && ReadPolicy.HasFlag(FrameReadPolicy.Import))
            || (options.InsertMode && ReadPolicy.HasFlag(FrameReadPolicy.Insert))
            || (options.ImportReferenceMode && ReadPolicy.HasFlag(FrameReadPolicy.Reference))
            || (options.WorkSessionReferenceModelSerialNumber >= 1000u && ReadPolicy.HasFlag(FrameReadPolicy.Worksession));

    internal bool MatchesWrite(FileWriteOptions options)
        => !options.WriteGeometryOnly && options.WriteUserData && (WritePolicy & (options switch {
            { WriteAsTemplate: true } => FrameWritePolicy.Template,
            { WriteSelectedObjectsOnly: true } => FrameWritePolicy.SelectedOnly,
            { UpdateDocumentPath: false } => FrameWritePolicy.Autosave | FrameWritePolicy.Clipboard,
            _ => FrameWritePolicy.Normal,
        })) is not FrameWritePolicy.None;

    internal abstract IO<bool> HasData(Guid plugInId, RhinoDoc doc, FileWriteOptions options);

    internal abstract IO<Option<(uint TypeCode, int Major, int Minor, ArchivableDictionary Payload)>> Prepare(Guid plugInId, RhinoDoc doc, FileWriteOptions options);

    internal abstract Fin<(bool Skipped, IO<Unit> Apply)> ReadPayload(Guid plugInId, RhinoDoc doc, BinaryArchiveReader reader, int major, int minor);

    internal abstract Fin<object> DecodeOffline(BinaryArchiveReader reader);
}

public sealed record ChunkFrame<T>(
    uint TypeCode,
    DictionaryCodec<T> Codec,
    T Default,
    Func<RhinoDoc, FileWriteOptions, IO<T>> Held,
    Func<RhinoDoc, T, IO<Unit>> Restore) : ChunkFrame(TypeCode) where T : notnull, IEquatable<T> {
    public int MinimumVersion { get; init; }

    public Seq<Func<JsonNode, Fin<JsonNode>>> Migrations { get; init; }

    public IO<Unit> Writable(RhinoDoc doc) => IO.lift(static () => Session.Product).Bind(id => Writable(id, doc));

    public IO<Unit> Writable(Guid plugInId, RhinoDoc doc)
        => IO.lift(() => DocumentArchive.Preserved(doc, plugInId).Find(TypeCode)
            .Match<Fin<Unit>>(Some: raw => Codec.Refusal(raw.Payload), None: static () => unit));

    internal override IO<bool> HasData(Guid plugInId, RhinoDoc doc, FileWriteOptions options)
        => IO.lift(() => DocumentArchive.Preserved(doc, plugInId).Find(TypeCode).IsSome)
            .Bind(preserved => preserved ? IO.pure(value: true) : Held(doc, options).Map(held => !held.Equals(Default)));

    internal override IO<Option<(uint TypeCode, int Major, int Minor, ArchivableDictionary Payload)>> Prepare(Guid plugInId, RhinoDoc doc, FileWriteOptions options)
        => IO.lift(() => DocumentArchive.Preserved(doc, plugInId).Find(TypeCode)).Bind(stored => stored.Match(
            Some: raw => IO.pure(Some((TypeCode, raw.Major, raw.Minor, raw.Payload))),
            None: () => Held(doc, options).Bind(held => held.Equals(Default)
                ? IO.pure(Option<(uint TypeCode, int Major, int Minor, ArchivableDictionary Payload)>.None)
                : IO.lift(() => Codec.ToDictionary(held).Map(dictionary => Some((TypeCode, Major: 1, Minor: 0, Payload: dictionary)))))));

    internal override Fin<(bool Skipped, IO<Unit> Apply)> ReadPayload(Guid plugInId, RhinoDoc doc, BinaryArchiveReader reader, int major, int minor)
        => DocumentArchive.ReadDictionary(reader, TypeCode).Bind(dictionary => Decode(dictionary).Map(envelope => envelope switch {
            Envelope<T, ArchivableDictionary>.Decoded { Value: var value }
                => (Skipped: false, Apply: Restore(doc, value) >> DocumentArchive.ClearPreserved(doc, plugInId, TypeCode)),
            Envelope<T, ArchivableDictionary>.Absent
                => (Skipped: false, Apply: DocumentArchive.ClearPreserved(doc, plugInId, TypeCode)),
            Envelope<T, ArchivableDictionary>.Newer { Raw: var raw }
                => (Skipped: true, Apply: DocumentArchive.StorePreserved(doc, plugInId, TypeCode, new PreservedChunk(major, minor, raw.Clone()))),
        }));

    internal override Fin<object> DecodeOffline(BinaryArchiveReader reader)
        => DocumentArchive.ReadDictionary(reader, TypeCode).Bind(Decode).Bind<object>(envelope => envelope switch {
            Envelope<T, ArchivableDictionary>.Decoded { Value: var value } => value,
            Envelope<T, ArchivableDictionary>.Absent => Fault.Of(RhinoReason.Missing, (Codec.Name, TypeCode)),
            Envelope<T, ArchivableDictionary>.Newer { Raw: var raw } => Codec.Refusal(raw),
        });

    private Fin<Envelope<T, ArchivableDictionary>> Decode(ArchivableDictionary stored)
        => MinimumVersion <= 0 || stored.Version < MinimumVersion || stored.Version >= Codec.Version
            ? Codec.FromDictionary(stored)
            : from valid in Fault.Unless(Migrations.Count >= Codec.Version - MinimumVersion, RhinoReason.Invalid, (Codec.Name, MinimumVersion, Codec.Version, Migrations.Count))
              from bytes in (stored.TryGetBytes(nameof(CodecKind.Json), out byte[] raw) ? Optional(raw) : None)
                  .ToFin(Fault.Of(RhinoReason.Unreadable, (Codec.Name, stored.Version)))
              from parsed in DictionaryCodec.Decoded(Codec.Name, () => JsonNode.Parse(bytes))
              from upgraded in Migrations.Skip(stored.Version - MinimumVersion).Take(Codec.Version - stored.Version).FoldM(parsed, static (current, step) => step(current)).As()
              from encoded in Try.lift(() => JsonSerializer.SerializeToUtf8Bytes(upgraded, DictionaryCodec.Options)).Run()
                  .MapFail(error => Fault.Of(RhinoReason.Unreadable, Codec.Name, inner: error))
              let target = new ArchivableDictionary(Codec.Version, Codec.Name)
              from decoded in Fault.Unless(target.Set(nameof(CodecKind.Json), encoded), RhinoReason.Declined, Codec.Name)
                  .Bind(_ => Codec.FromDictionary(target))
              select decoded;
}

public sealed record ArchiveCompatibility {
    private ArchiveCompatibility(int rhinoVersion, bool writeUserData, bool writeRenderMeshes, bool writeAnalysisMeshes)
        => (RhinoVersion, WriteUserData, WriteRenderMeshes, WriteAnalysisMeshes) = (rhinoVersion, writeUserData, writeRenderMeshes, writeAnalysisMeshes);

    public int RhinoVersion { get; }

    public bool WriteUserData { get; }

    public bool WriteRenderMeshes { get; }

    public bool WriteAnalysisMeshes { get; }

    public static Fin<ArchiveCompatibility> For(int rhinoMajorVersion, bool writeUserData = true, bool writeRenderMeshes = true, bool writeAnalysisMeshes = true)
        => Fault.Unless(
                rhinoMajorVersion >= SerializationOptions.MinRhinoVersion && rhinoMajorVersion <= SerializationOptions.MaxRhinoVersion,
                RhinoReason.OutOfRange,
                (RhinoVersion: rhinoMajorVersion, Min: SerializationOptions.MinRhinoVersion, Max: SerializationOptions.MaxRhinoVersion))
            .Map(_ => new ArchiveCompatibility(rhinoMajorVersion, writeUserData, writeRenderMeshes, writeAnalysisMeshes));

    public SerializationOptions ToSerializationOptions()
        => new() {
            RhinoVersion = RhinoVersion,
            WriteUserData = WriteUserData,
            WriteRenderMeshes = WriteRenderMeshes,
            WriteAnalysisMeshes = WriteAnalysisMeshes,
        };

    public File3dmWriteOptions ToFile3dmWriteOptions() {
        File3dmWriteOptions options = new() {
            Version = RhinoVersion,
            SaveUserData = WriteUserData,
        };
        options.EnableRenderMeshes(ObjectType.AnyObject, WriteRenderMeshes);
        options.EnableAnalysisMeshes(ObjectType.AnyObject, WriteAnalysisMeshes);
        return options;
    }
}

internal sealed record PreservedChunk(int Major, int Minor, ArchivableDictionary Payload);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentArchive {
    private sealed record ChunkResult<T>(uint TypeCode, int Major, int Minor, long Position, string Dump, Fin<Option<T>> Outcome);

    private const uint ShortChunkMask = 0x8000_0000u;
    private const uint UserChunkMask = 0x4000_0000u;
    private const int DumpDepth = 2;

    // --- [VALIDATION]

    public static bool IsValidUserTypeCode(uint typeCode) => (typeCode & ShortChunkMask) is 0u && (typeCode & UserChunkMask) is not 0u;

    // --- [WRITES]

    public static IO<bool> ShouldWrite(Guid plugInId, RhinoDoc doc, FileWriteOptions options, Seq<ChunkFrame> frames)
        => frames.Filter(frame => frame.MatchesWrite(options))
            .ExistsM(frame => frame.HasData(plugInId, doc, options))
            .Map(filled => filled || (!options.WriteGeometryOnly && options.WriteUserData && !PreservedUnknown(doc, plugInId, frames).IsEmpty));

    public static IO<Unit> Write(Guid plugInId, RhinoDoc doc, BinaryArchiveWriter archive, FileWriteOptions options, Seq<ChunkFrame> frames) {
        Seq<ChunkFrame> matching = frames.Filter(frame => frame.MatchesWrite(options)).Strict();
        IO<Unit> work =
            from preserved in IO.lift(() => !options.WriteGeometryOnly && options.WriteUserData
                ? PreservedUnknown(doc, plugInId, frames)
                : Seq<(uint TypeCode, PreservedChunk Chunk)>())
            from valid in IO.lift(() => (matching.Map(static frame => frame.TypeCode) + preserved.Map(static row => row.TypeCode))
                .Traverse(static code => Fault.Unless(IsValidUserTypeCode(code), RhinoReason.Invalid, code)).As())
            from prepared in matching.MapM(frame => frame.Prepare(plugInId, doc, options))
            let chunks = prepared.Somes() + preserved.Map(static row => (row.TypeCode, row.Chunk.Major, row.Chunk.Minor, row.Chunk.Payload))
            from written in chunks.IterM(chunk => WriteChunk(archive, chunk.TypeCode, chunk.Major, chunk.Minor, chunk.Payload))
            select unit;
        return work | @catch(error => IO.lift(() => ignore(archive.WriteErrorOccured = true)) >> IO.fail<Unit>(error));
    }

    internal static IO<Unit> WriteChunk(BinaryArchiveWriter archive, uint typeCode, int major, int minor, ArchivableDictionary payload)
        => (from valid in IO.lift(() => Fault.Unless(IsValidUserTypeCode(typeCode), RhinoReason.Invalid, typeCode))
            from chunk in Scopes.Acquired(IO.lift(() => Fault.Unless(archive.BeginWrite3dmChunk(typeCode, 0L), RhinoReason.Declined, typeCode)),
                _ => Calls.Accepted(archive.EndWrite3dmChunk))
            from written in IO.lift(() => {
                archive.Write3dmChunkVersion(major, minor);
                archive.WriteDictionary(payload);
            }).MapFail(error => Fault.Of(RhinoReason.Unwritable, typeCode, inner: error))
            select written).Bracket();

    // --- [READS]

    public static IO<Seq<ArchiveDiagnostic>> Read(Guid plugInId, RhinoDoc doc, BinaryArchiveReader archive, FileReadOptions options, Seq<ChunkFrame> frames) {
        HashMap<uint, ChunkFrame> byCode = toHashMap(frames.Map(static frame => (frame.TypeCode, frame)));
        return IO.lift(() => ReadChunks(archive, (typeCode, major, minor) => byCode.Find(typeCode).Match(
                Some: frame => frame.MatchesRead(options)
                    ? frame.ReadPayload(plugInId, doc, archive, major, minor)
                        .Map(static read => (read.Skipped, Action: Some(read.Apply)))
                    : (Skipped: true, Action: Option<IO<Unit>>.None),
                None: () => ReadDictionary(archive, typeCode).Map(payload => (
                    Skipped: true,
                    Action: Some(StorePreserved(doc, plugInId, typeCode, new PreservedChunk(major, minor, payload.Clone()))))))))
            .Bind(entries => entries.FoldM(Seq<ArchiveDiagnostic>(), (diagnostics, entry) => {
                Seq<ArchiveDiagnostic> Reported(Error error) => diagnostics.Add(new ArchiveDiagnostic(entry.TypeCode, entry.Major, entry.Minor, entry.Position, entry.Dump, error));
                return entry.Outcome.Match(
                    Succ: action => action.IfNone(unitIO).Map(_ => diagnostics)
                        | @catch(static error => !error.Is(Errors.Cancelled), error => IO.lift(() => ignore(archive.ReadErrorOccured = true).Return(Reported(error)))),
                    Fail: error => IO.pure(Reported(error)));
            }));
    }

    public static IO<HashMap<uint, Fin<object>>> ReadOffline(Guid plugInId, File3dm file, File3dmPlugInData entry, Seq<ChunkFrame> frames) {
        HashMap<uint, ChunkFrame> byCode = toHashMap(frames.Map(static frame => (frame.TypeCode, frame)));
        return Calls.Captured<HashMap<uint, Fin<object>>>(answer => IO.lift(() => Fault.Unless(
            file.PlugInData.TryRead(entry, (_, archive) => {
                Seq<ChunkResult<object>> entries = ReadChunks(archive, (typeCode, _, _) => byCode.Find(typeCode).Match(
                    Some: frame => frame.DecodeOffline(archive).Map(static value => (Skipped: false, Value: Some(value))),
                    None: static () => (Skipped: true, Value: Option<object>.None)));
                HashMap<uint, Fin<object>> decoded = entries.Fold(HashMap<uint, Fin<object>>(), static (map, row) => row.Outcome.Match(
                    Succ: found => found.Match(Some: value => map.AddOrUpdate(row.TypeCode, value), None: () => map),
                    Fail: error => map.AddOrUpdate(row.TypeCode, error)));
                answer(decoded);
                return true;
            }),
            RhinoReason.Unreadable,
            plugInId)));
    }

    internal static Fin<ArchivableDictionary> ReadDictionary(BinaryArchiveReader archive, uint typeCode)
        => Try.lift(archive.ReadDictionary).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, typeCode, inner: error));

    private static Seq<ChunkResult<T>> ReadChunks<T>(BinaryArchiveReader archive, Func<uint, int, int, Fin<(bool Skipped, Option<T> Value)>> handle)
        => toSeq(LanguageExt.List.unfold(!archive.AtEnd(), active => active ? NextChunk(archive, handle) : None)).Strict();

    private static Option<(ChunkResult<T>, bool)> NextChunk<T>(BinaryArchiveReader archive, Func<uint, int, int, Fin<(bool Skipped, Option<T> Value)>> handle) {
        ulong start = archive.CurrentPosition;
        long position = long.CreateSaturating(start);
        bool prior = archive.ReadErrorOccured;
        archive.ReadErrorOccured = false;
        bool opened = archive.BeginRead3dmChunk(out uint code, out _);
        (bool skipped, int major, int minor, Fin<Option<T>> outcome) = (true, 0, 0, Option<T>.None);
        try {
            (skipped, outcome) = opened
                ? Try.lift(() => archive.Read3dmChunkVersion(out major, out minor)).Run()
                    .MapFail(error => Fault.Of(RhinoReason.Unreadable, (code, position), inner: error))
                    .Bind(_ => Try.lift<(bool Skipped, Option<T> Value)>(() => handle(code, major, minor)).Run())
                    .Match<(bool, Fin<Option<T>>)>(Succ: static result => (result.Skipped, result.Value), Fail: static error => (true, error))
                : (true, Fault.Of(RhinoReason.Unreadable, position));
        } finally {
            bool ended = !opened || archive.EndRead3dmChunk(suppressPartiallyReadChunkWarning: skipped);
            outcome = (!ended || archive.ReadErrorOccured) && outcome.IsSucc ? Fault.Of(RhinoReason.Unreadable, (code, major, minor, position)) : outcome;
            archive.ReadErrorOccured |= prior;
        }

        bool more = !archive.AtEnd();
        return opened || more
            ? Some((new ChunkResult<T>(code, major, minor, position, outcome.IsFail ? DumpChunk(archive, start) : "", outcome), opened && more && archive.CurrentPosition > start))
            : None;
    }

    private static string DumpChunk(BinaryArchiveReader archive, ulong start) {
        ulong resume = archive.CurrentPosition;
        try {
            using TextLog log = new();
            return Try.lift(() => archive.SeekFromStart(start) ? ignore(archive.Dump3dmChunk(log, DumpDepth)).Return(log.ToString()) : "").Run().IfFail("");
        } finally {
            _ = archive.SeekFromStart(resume);
            archive.ReadErrorOccured = true;
        }
    }

    // --- [PRESERVATION]

    internal static HashMap<uint, PreservedChunk> Preserved(RhinoDoc doc, Guid plugInId)
        => doc.RuntimeData.TryGetValue<Atom<HashMap<uint, PreservedChunk>>>((typeof(PreservedChunk), plugInId))?.Value ?? [];

    internal static IO<Unit> StorePreserved(RhinoDoc doc, Guid plugInId, uint typeCode, PreservedChunk chunk)
        => IO.lift(() => ignore(doc.RuntimeData.GetValue((typeof(PreservedChunk), plugInId), static _ => Atom(HashMap<uint, PreservedChunk>()))
            .Swap(held => held.AddOrUpdate(typeCode, chunk))));

    internal static IO<Unit> ClearPreserved(RhinoDoc doc, Guid plugInId, uint typeCode)
        => IO.lift(() => ignore(doc.RuntimeData.TryGetValue<Atom<HashMap<uint, PreservedChunk>>>((typeof(PreservedChunk), plugInId))?.Swap(held => held.Remove(typeCode))));

    private static Seq<(uint TypeCode, PreservedChunk Chunk)> PreservedUnknown(RhinoDoc doc, Guid plugInId, Seq<ChunkFrame> frames)
        => toSeq(Preserved(doc, plugInId).RemoveRange(frames.Map(static frame => frame.TypeCode)).AsIterable()).Strict();
}
