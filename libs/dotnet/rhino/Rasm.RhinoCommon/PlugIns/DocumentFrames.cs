using System.Text.Json;
using System.Text.Json.Nodes;
using Rasm.Data;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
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

    internal bool MatchesRead(FileReadOptions options)
        => (options.OpenMode && ReadPolicy.HasFlag(FrameReadPolicy.Open))
            || (options.NewMode && ReadPolicy.HasFlag(FrameReadPolicy.New))
            || (options.ImportMode && ReadPolicy.HasFlag(FrameReadPolicy.Import))
            || (options.InsertMode && ReadPolicy.HasFlag(FrameReadPolicy.Insert))
            || (options.ImportReferenceMode && ReadPolicy.HasFlag(FrameReadPolicy.Reference))
            || (options.WorkSessionReferenceModelSerialNumber >= 1000u && ReadPolicy.HasFlag(FrameReadPolicy.Worksession));

    internal bool MatchesWrite(FileWriteOptions options)
        => !options.WriteGeometryOnly
            && options.WriteUserData
            && (options.WriteAsTemplate
                ? WritePolicy.HasFlag(FrameWritePolicy.Template)
                : options.WriteSelectedObjectsOnly
                    ? WritePolicy.HasFlag(FrameWritePolicy.SelectedOnly)
                    : !options.UpdateDocumentPath
                        ? WritePolicy.HasFlag(FrameWritePolicy.Autosave) || WritePolicy.HasFlag(FrameWritePolicy.Clipboard)
                        : WritePolicy.HasFlag(FrameWritePolicy.Normal));

    internal abstract IO<bool> Filled(Guid plugInId, RhinoDoc doc, FileWriteOptions options);

    internal abstract IO<Unit> WritePayload(Guid plugInId, RhinoDoc doc, BinaryArchiveWriter writer, FileWriteOptions options);

    internal abstract Fin<(bool Skipped, IO<Unit> Apply)> ReadPayload(Guid plugInId, RhinoDoc doc, BinaryArchiveReader reader, int major, int minor);

    internal abstract Fin<object> DecodeOffline(BinaryArchiveReader reader, int major, int minor);
}

public sealed record ChunkFrame<T>(
    uint TypeCode,
    DictionaryCodec<T> Codec,
    T Default,
    Func<RhinoDoc, FileWriteOptions, IO<T>> Held,
    Func<RhinoDoc, T, IO<Unit>> Restore) : ChunkFrame(TypeCode) where T : notnull, IEquatable<T> {
    public int MinimumVersion { get; init; }

    public Seq<Func<JsonNode, Fin<JsonNode>>> Migrations { get; init; }

    public static ChunkFrame<T> From(ArchiveFrame<T> frame) => new(frame.TypeCode, frame.Codec, frame.Default, frame.Held, frame.Restore);

    public IO<Unit> Writable(RhinoDoc doc) => Writable(Session.Product.IfFail(Guid.Empty), doc);

    public IO<Unit> Writable(Guid plugInId, RhinoDoc doc)
        => DocumentArchive.Preserved(doc, plugInId, TypeCode)
            .Bind(newer => newer.Traverse(raw => IO.fail<Unit>(Codec.Refusal(raw.Payload))).As().Map(unit));

    internal override IO<bool> Filled(Guid plugInId, RhinoDoc doc, FileWriteOptions options)
        => DocumentArchive.Preserved(doc, plugInId, TypeCode)
            .Bind(newer => newer.IsSome ? IO.pure(value: true) : Held(doc, options).Map(held => !held.Equals(Default)));

    internal override IO<Unit> WritePayload(Guid plugInId, RhinoDoc doc, BinaryArchiveWriter writer, FileWriteOptions options)
        => DocumentArchive.Preserved(doc, plugInId, TypeCode).Bind(newer => newer.Match(
            Some: held => DocumentArchive.WriteChunk(writer, TypeCode, held.Major, held.Minor, held.Payload),
            None: () => Held(doc, options)
                .Bind(held => IO.lift(() => Codec.ToDictionary(held)))
                .Bind(dictionary => DocumentArchive.WriteChunk(writer, TypeCode, major: 1, minor: 0, dictionary))));

    internal override Fin<(bool Skipped, IO<Unit> Apply)> ReadPayload(Guid plugInId, RhinoDoc doc, BinaryArchiveReader reader, int major, int minor)
        => DocumentArchive.ReadDictionary(reader, TypeCode).Bind(dictionary => Decode(dictionary).Map(envelope => envelope switch {
            Envelope<T, ArchivableDictionary>.Decoded { Value: var value }
                => (Skipped: false, Apply: Restore(doc, value) >> DocumentArchive.ClearPreserved(doc, plugInId, TypeCode)),
            Envelope<T, ArchivableDictionary>.Absent
                => (Skipped: false, Apply: DocumentArchive.ClearPreserved(doc, plugInId, TypeCode)),
            Envelope<T, ArchivableDictionary>.Newer { Raw: var raw }
                => (Skipped: true, Apply: DocumentArchive.StorePreserved(doc, plugInId, TypeCode, new PreservedChunk(major, minor, raw.Clone()))),
        }));

    internal override Fin<object> DecodeOffline(BinaryArchiveReader reader, int major, int minor)
        => DocumentArchive.ReadDictionary(reader, TypeCode).Bind(Decode).Bind<object>(envelope => envelope switch {
            Envelope<T, ArchivableDictionary>.Decoded { Value: var value } => Fin.Succ<object>(value),
            Envelope<T, ArchivableDictionary>.Absent => Fault.Of(RhinoReason.Missing, (Codec.Name, TypeCode)),
            Envelope<T, ArchivableDictionary>.Newer { Raw: var raw } => Codec.Refusal(raw),
        });

    private Fin<Envelope<T, ArchivableDictionary>> Decode(ArchivableDictionary stored) {
        if (MinimumVersion <= 0 || stored.Version < MinimumVersion || stored.Version >= Codec.Version)
            return Codec.FromDictionary(stored);

        int needed = Codec.Version - MinimumVersion;
        int start = stored.Version - MinimumVersion;
        int steps = Codec.Version - stored.Version;
        return from valid in Fault.Unless(needed > 0 && Migrations.Count >= needed, RhinoReason.Invalid, (Codec.Name, MinimumVersion, Codec.Version, Migrations.Count))
               from bytes in (stored.TryGetBytes(nameof(CodecKind.Json), out byte[] raw) ? Optional(raw) : None)
                   .ToFin(Fault.Of(RhinoReason.Unreadable, (Codec.Name, stored.Version)))
               from parsed in DictionaryCodec.Decoded(Codec.Name, () => JsonNode.Parse(bytes))
               from upgraded in Migrations.Skip(start).Take(steps).FoldM(parsed, static (current, step) => step(current)).As()
               from encoded in Try.lift(() => JsonSerializer.SerializeToUtf8Bytes(upgraded, DictionaryCodec.Options)).Run()
                   .MapFail(error => Fault.Of(RhinoReason.Unreadable, Codec.Name, inner: error))
               let target = new ArchivableDictionary(Codec.Version, Codec.Name)
               from decoded in Fault.Unless(target.Set(nameof(CodecKind.Json), encoded), RhinoReason.Declined, Codec.Name)
                   .Bind(_ => Codec.FromDictionary(target))
               select decoded;
    }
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

file sealed record ChunkResult<T>(uint TypeCode, int Major, int Minor, long Position, string Dump, Fin<Option<T>> Outcome);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentArchive {
    private const uint ShortChunkMask = 0x8000_0000u;
    private const uint UserChunkMask = 0x4000_0000u;
    private const int DumpDepth = 2;

    // --- [VALIDATION]

    public static bool IsValidUserTypeCode(uint typeCode) => (typeCode & ShortChunkMask) == 0u && (typeCode & UserChunkMask) != 0u;

    // --- [WRITES]

    public static IO<bool> ShouldWrite(Guid plugInId, RhinoDoc doc, FileWriteOptions options, Seq<ChunkFrame> frames)
        => frames.Filter(frame => frame.MatchesWrite(options))
            .FoldM(initial: false, (filled, frame) => filled ? IO.pure(value: true) : frame.Filled(plugInId, doc, options))
            .Bind(filled => filled
                ? IO.pure(value: true)
                : IO.lift(() => !options.WriteGeometryOnly && options.WriteUserData && !PreservedUnknown(doc, plugInId, frames).IsEmpty));

    public static IO<Unit> Write(Guid plugInId, RhinoDoc doc, BinaryArchiveWriter archive, FileWriteOptions options, Seq<ChunkFrame> frames) {
        Seq<ChunkFrame> matching = frames.Filter(frame => frame.MatchesWrite(options)).Strict();
        IO<Unit> work =
            from valid in IO.lift(() => matching.Traverse(static frame =>
                Fault.Unless(IsValidUserTypeCode(frame.TypeCode), RhinoReason.Invalid, frame.TypeCode)).As())
            from writtenFrames in matching.IterM(frame =>
                frame.Filled(plugInId, doc, options).Bind(filled => when(filled, frame.WritePayload(plugInId, doc, archive, options)).As()))
            from preserved in IO.lift(() => !options.WriteGeometryOnly && options.WriteUserData
                ? PreservedUnknown(doc, plugInId, frames)
                : Seq<(uint TypeCode, PreservedChunk Chunk)>())
            from writtenUnknown in preserved.IterM(row => WriteChunk(archive, row.TypeCode, row.Chunk.Major, row.Chunk.Minor, row.Chunk.Payload))
            select unit;
        return work | @catch(error => IO.lift(() => ignore(archive.WriteErrorOccured = true)) >> IO.fail<Unit>(error));
    }

    internal static IO<Unit> WriteChunk(BinaryArchiveWriter archive, uint typeCode, int major, int minor, ArchivableDictionary payload)
        => IO.lift(() => Fault.Unless(IsValidUserTypeCode(typeCode), RhinoReason.Invalid, typeCode))
            .Bind(_ => use(
                    IO.lift(() => Fault.Unless(archive.BeginWrite3dmChunk(typeCode, 0L), RhinoReason.Declined, typeCode)),
                    _ => Calls.Accepted(archive.EndWrite3dmChunk))
                .Bind(_ => from versioned in IO.lift(() => Fault.Unless(archive.Write3dmChunkVersion(major, minor), RhinoReason.Declined, (typeCode, major, minor)))
                           from written in IO.lift(() => archive.WriteDictionary(payload))
                           from clean in IO.lift(() => Fault.Unless(!archive.WriteErrorOccured, RhinoReason.Unwritable, typeCode))
                           select unit)
                .Bracket());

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
            .Bind(entries => entries.FoldM(Seq<ArchiveDiagnostic>(), (diagnostics, entry) => entry.Outcome.Match(
                Succ: action => action.Match(
                    Some: apply => apply.Map(_ => diagnostics)
                        | @catch(static error => !error.Is(Errors.Cancelled), error => IO.lift(() => ignore(archive.ReadErrorOccured = true))
                            .Map(_ => diagnostics.Add(new ArchiveDiagnostic(entry.TypeCode, entry.Major, entry.Minor, entry.Position, entry.Dump, error)))),
                    None: () => IO.pure(diagnostics)),
                Fail: error => IO.pure(diagnostics.Add(new ArchiveDiagnostic(entry.TypeCode, entry.Major, entry.Minor, entry.Position, entry.Dump, error))))));
    }

    public static IO<HashMap<uint, Fin<object>>> ReadOffline(Guid plugInId, File3dm file, File3dmPlugInData entry, Seq<ChunkFrame> frames) {
        HashMap<uint, ChunkFrame> byCode = toHashMap(frames.Map(static frame => (frame.TypeCode, frame)));
        return Calls.Captured<HashMap<uint, Fin<object>>>(answer => IO.lift(() => Fault.Unless(
            file.PlugInData.TryRead(entry, (_, archive) => {
                Seq<ChunkResult<object>> entries = ReadChunks(archive, (typeCode, major, minor) => byCode.Find(typeCode).Match(
                    Some: frame => frame.DecodeOffline(archive, major, minor).Map(static value => (Skipped: false, Value: Some(value))),
                    None: static () => (Skipped: true, Value: Option<object>.None)));
                HashMap<uint, Fin<object>> decoded = entries.Fold(HashMap<uint, Fin<object>>(), static (map, row) => row.Outcome.Match(
                    Succ: found => found.Match(Some: value => map.AddOrUpdate(row.TypeCode, Fin.Succ(value)), None: () => map),
                    Fail: error => map.AddOrUpdate(row.TypeCode, error)));
                answer(decoded);
                return true;
            }),
            RhinoReason.Unreadable,
            plugInId)));
    }

    internal static Fin<ArchivableDictionary> ReadDictionary(BinaryArchiveReader archive, uint typeCode)
        => Try.lift(archive.ReadDictionary).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, typeCode, inner: error))
            .Bind(dictionary => Optional(dictionary).ToFin(Fault.Of(RhinoReason.Unreadable, typeCode)))
            .Bind(dictionary => Fault.Unless(!archive.ReadErrorOccured, RhinoReason.Unreadable, typeCode).Map(_ => dictionary));

    private static Seq<ChunkResult<T>> ReadChunks<T>(BinaryArchiveReader archive, Func<uint, int, int, Fin<(bool Skipped, Option<T> Value)>> handle)
        => toSeq(LanguageExt.List.unfold(true, active => {
            if (!active || archive.AtEnd())
                return Option<(ChunkResult<T>, bool)>.None;

            ulong startOffset = archive.CurrentPosition;
            long position = long.CreateSaturating(startOffset);
            if (!archive.BeginRead3dmChunk(out uint typeCode, out _)) {
                if (archive.AtEnd())
                    return Option<(ChunkResult<T>, bool)>.None;

                string dump = DumpChunk(archive, startOffset);
                archive.ReadErrorOccured = true;
                return Some((new ChunkResult<T>(0u, 0, 0, position, dump, Fault.Of(RhinoReason.Unreadable, position)), false));
            }

            (bool skipped, int major, int minor, Fin<Option<T>> outcome) = (true, 0, 0, Option<T>.None);
            try {
                if (archive.Read3dmChunkVersion(out int readMajor, out int readMinor)) {
                    (major, minor) = (readMajor, readMinor);
                    Fin<(bool Skipped, Option<T> Value)> handled = Try.lift(() => handle(typeCode, readMajor, readMinor)).Run().Bind(identity);
                    (skipped, outcome) = handled.Match(
                        Succ: static result => (result.Skipped, Fin.Succ(result.Value)),
                        Fail: static error => (true, Fin.Fail<Option<T>>(error)));
                } else {
                    outcome = Fault.Of(RhinoReason.Unreadable, (typeCode, position));
                }
            } finally {
                bool ended = archive.EndRead3dmChunk(suppressPartiallyReadChunkWarning: skipped);
                if (!ended && outcome.IsSucc)
                    outcome = Fault.Of(RhinoReason.Unreadable, (typeCode, major, minor, position));
            }

            if (outcome.IsFail) {
                ulong afterOffset = archive.CurrentPosition;
                string dump = DumpChunk(archive, startOffset);
                _ = archive.SeekFromStart(afterOffset);
                archive.ReadErrorOccured = true;
                return Some((new ChunkResult<T>(typeCode, major, minor, position, dump, outcome), !archive.AtEnd()));
            }

            return Some((new ChunkResult<T>(typeCode, major, minor, position, "", outcome), !archive.AtEnd()));
        })).Strict();

    private static string DumpChunk(BinaryArchiveReader archive, ulong startOffset)
        => Try.lift(() => {
            if (!archive.SeekFromStart(startOffset))
                return "";

            using TextLog log = new();
            _ = archive.Dump3dmChunk(log, DumpDepth);
            return log.ToString();
        }).Run().IfFail("");

    // --- [PRESERVATION]

    internal static IO<Option<PreservedChunk>> Preserved(RhinoDoc doc, Guid plugInId, uint typeCode)
        => IO.lift(() => Optional(doc.RuntimeData.TryGetValue<PreservedChunk>((plugInId, typeCode))));

    internal static IO<Unit> StorePreserved(RhinoDoc doc, Guid plugInId, uint typeCode, PreservedChunk chunk)
        => IO.lift(() => {
            doc.RuntimeData[(plugInId, typeCode)] = chunk;
            Atom<HashSet<uint>> index = doc.RuntimeData.GetValue((typeof(PreservedChunk), plugInId), static _ => Atom(HashSet<uint>()));
            _ = index.Swap(held => held.TryAdd(typeCode));
        });

    internal static IO<Unit> ClearPreserved(RhinoDoc doc, Guid plugInId, uint typeCode)
        => IO.lift(() => {
            _ = doc.RuntimeData.Remove((plugInId, typeCode));
            Optional(doc.RuntimeData.TryGetValue<Atom<HashSet<uint>>>((typeof(PreservedChunk), plugInId)))
                .Iter(index => ignore(index.Swap(held => held.Remove(typeCode))));
        });

    private static Seq<(uint TypeCode, PreservedChunk Chunk)> PreservedUnknown(RhinoDoc doc, Guid plugInId, Seq<ChunkFrame> frames) {
        HashSet<uint> known = toHashSet(frames.Map(static frame => frame.TypeCode));
        return Optional(doc.RuntimeData.TryGetValue<Atom<HashSet<uint>>>((typeof(PreservedChunk), plugInId)))
            .Map(index => toSeq(index.Value)
                .Filter(code => !known.Contains(code))
                .Choose(code => Optional(doc.RuntimeData.TryGetValue<PreservedChunk>((plugInId, code))).Map(chunk => (code, chunk)))
                .Strict())
            .IfNone([]);
    }
}
