using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Documents;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects.Custom;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Attachments;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record DocumentFrame {
    internal abstract IO<bool> Filled(RhinoDoc doc, FileWriteOptions options);
    internal abstract IO<Unit> Write(RhinoDoc doc, BinaryArchiveWriter writer, FileWriteOptions options);
    internal abstract IO<Unit> Read(RhinoDoc doc, BinaryArchiveReader reader);
}

public sealed record ArchiveFrame<T>(
    uint TypeCode, DictionaryCodec<T> Codec, T Default,
    Func<RhinoDoc, FileWriteOptions, IO<T>> Held, Func<RhinoDoc, T, IO<Unit>> Restore) : DocumentFrame where T : notnull, IEquatable<T> {
    public IO<Unit> Writable(RhinoDoc doc)
        => Newer(doc).Bind(newer => IO.lift(newer.Match<Fin<Unit>>(Some: raw => Codec.Refusal(raw), None: static () => unit)));

    internal override IO<bool> Filled(RhinoDoc doc, FileWriteOptions options)
        => Newer(doc).Bind(newer => newer.IsSome ? IO.pure(value: true) : Held(doc, options).Map(held => !held.Equals(Default)));

    internal override IO<Unit> Write(RhinoDoc doc, BinaryArchiveWriter writer, FileWriteOptions options)
        => Newer(doc).Bind(newer => newer.Match(
            Some: raw => AttachedData.Write(writer, TypeCode, raw),
            None: () => Held(doc, options).Bind(value => Codec.Write(writer, TypeCode, value))));

    internal override IO<Unit> Read(RhinoDoc doc, BinaryArchiveReader reader)
        => Codec.Read(reader, TypeCode).Bind(stored => stored switch {
            Envelope<T, ArchivableDictionary>.Decoded { Value: var value } => Restore(doc, value) >> Forget(doc),
            Envelope<T, ArchivableDictionary>.Absent => Forget(doc),
            Envelope<T, ArchivableDictionary>.Newer { Raw: var raw } => IO.lift(() => ignore(doc.RuntimeData[this] = raw)),
        });

    private IO<Unit> Forget(RhinoDoc doc) => IO.lift(() => ignore(doc.RuntimeData.Remove(this)));

    private IO<Option<ArchivableDictionary>> Newer(RhinoDoc doc) => IO.lift(() => Optional(doc.RuntimeData.TryGetValue<ArchivableDictionary>(this)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AttachedData {

    // --- [FRAMES]

    public static IO<bool> ShouldWrite(RhinoDoc doc, FileWriteOptions options, Seq<DocumentFrame> frames)
        => options is { WriteGeometryOnly: false, WriteUserData: true, WriteSelectedObjectsOnly: false }
            ? frames.ExistsM(frame => frame.Filled(doc, options))
            : IO.pure(value: false);

    public static IO<Unit> Write(RhinoDoc doc, BinaryArchiveWriter writer, FileWriteOptions options, Seq<DocumentFrame> frames)
        => frames.IterM(frame => frame.Write(doc, writer, options)).Uninterrupted;

    public static IO<Unit> Read(RhinoDoc doc, BinaryArchiveReader reader, FileReadOptions options, Seq<DocumentFrame> frames)
        => when(options.OpenMode || options.NewMode, frames.IterM(frame => frame.Read(doc, reader))).As().Uninterrupted;

    internal static IO<Unit> Write(BinaryArchiveWriter writer, uint typeCode, ArchivableDictionary dictionary)
        => use(IO.lift(() => Fault.Unless(writer.BeginWrite3dmChunk(typeCode, majorVersion: 1, minorVersion: 0), RhinoReason.Declined, typeCode)),
                _ => Calls.Accepted(() => writer.EndWrite3dmChunk() && !writer.WriteErrorOccured))
            .Bind(_ => IO.lift(() => {
                writer.WriteDictionary(dictionary);
                return Fault.Unless(!writer.WriteErrorOccured, RhinoReason.Unwritable, typeCode);
            }))
            .Bracket();

    public static IO<Seq<T>> Read<T>(File3dm archive, Guid plugIn, Func<BinaryArchiveReader, IO<T>> read)
        => from environment in IO.env
           from entries in IO.lift(() => Conversions.Rows(archive.PlugInData).Filter(data => data.PlugInId == plugIn).Strict())
           from values in entries.MapM(entry => Calls.Captured<T>(answer => IO.lift(() => Fault.Unless(
               archive.PlugInData.TryRead(entry, (_, reader) => {
                   answer(read(reader).RunSafe(environment)
                       .Bind(value => Fault.Unless(!reader.ReadErrorOccured, RhinoReason.Unreadable, plugIn).Map(_ => value)));
                   return true;
               }),
               RhinoReason.Unreadable, plugIn))))
           select values;

    // --- [USER_DATA]

    public static IO<Unit> Copy(CommonObject source, CommonObject destination)
        => Hosted(source, destination, IO.lift(() => UserData.Copy(source, destination)));

    public static IO<Unit> Move(CommonObject source, CommonObject destination, bool append)
        => Hosted(source, destination, IO.lift(() => UserData.MoveUserDataFrom(source)).Bind(id =>
            id == Guid.Empty
                ? unitIO
                : IO.lift(() => UserData.MoveUserDataTo(destination, id, append))
                    .Catch(error => IO.lift(() => UserData.MoveUserDataTo(source, id, append: true))
                        .Catch(rollback => IO.fail<Unit>(Error.Many(error, rollback)))
                        >> IO.fail<Unit>(error))));

    private static IO<T> Hosted<T>(CommonObject first, CommonObject second, IO<T> work)
        => IO.lift(() => first.IsDocumentControlled || second.IsDocumentControlled).Bind(hosted => hosted ? work.OnMainThread : work).Uninterrupted;
}
