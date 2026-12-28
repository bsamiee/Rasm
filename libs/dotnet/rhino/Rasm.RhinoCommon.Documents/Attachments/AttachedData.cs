using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.Collections;
using Rhino.DocObjects.Custom;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Attachments;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AttachedData {

    // --- [ARCHIVES]

    internal static Fin<ArchivableDictionary> Dictionary(BinaryArchiveReader reader, object subject)
        => Try.lift(reader.ReadDictionary).Run().Bind(stored => Fault.Unless(!reader.ReadErrorOccured, RhinoReason.Unreadable, subject).Bind(_ => Conversions.Required(stored, subject: subject)));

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
