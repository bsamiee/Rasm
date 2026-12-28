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

public abstract record DocumentData(string Name) {
    public Func<FileReadOptions, bool> Reads { get; init; } = static options => options.OpenMode || options.NewMode;

    public Func<FileWriteOptions, bool> Writes { get; init; } = static options => !options.WriteSelectedObjectsOnly;

    internal abstract IO<Option<Func<Fin<ArchivableDictionary>>>> Pending(RhinoDoc doc, FileWriteOptions options);

    internal abstract Fin<Option<IO<Unit>>> Restored(RhinoDoc doc, ArchivableDictionary stored);

    // --- [WRITES]

    public static IO<bool> ShouldWrite(RhinoDoc doc, Guid plugIn, FileWriteOptions options, Seq<DocumentData> data)
        => Entries(doc, plugIn, options, data).Map(static entries => !entries.IsEmpty);

    public static IO<Unit> Write(RhinoDoc doc, Guid plugIn, BinaryArchiveWriter writer, FileWriteOptions options, Seq<DocumentData> data)
        => (from entries in Entries(doc, plugIn, options, data)
            let root = new ArchivableDictionary()
            from stored in IO.lift(() => entries.Map(entry => entry.Payload().Bind(payload => root.Put(entry.Name, payload))).Strict())
            from written in IO.lift(() => {
                writer.WriteDictionary(root);
                return Fault.Unless(!writer.WriteErrorOccured, RhinoReason.Unwritable, plugIn);
            })
            from complete in IO.lift(stored.Traverse(identity).As())
            select written).Uninterrupted;

    private static IO<Seq<(string Name, Func<Fin<ArchivableDictionary>> Payload)>> Entries(RhinoDoc doc, Guid plugIn, FileWriteOptions options, Seq<DocumentData> data)
        => options.WriteGeometryOnly || !options.WriteUserData
            ? IO.pure(Seq<(string Name, Func<Fin<ArchivableDictionary>> Payload)>())
            : from kept in Kept(doc, plugIn).ValueIO
              from pending in data.Filter(row => row.Writes(options) && !kept.ContainsKey(row.Name))
                  .MapM(row => row.Pending(doc, options).Map(found => found.Map(payload => (row.Name, Payload: payload))))
              select (pending.Somes() + toSeq(kept.AsIterable())
                  .Filter(entry => data.Find(row => string.Equals(row.Name, entry.Key, StringComparison.Ordinal))
                      .Match(Some: row => row.Writes(options), None: () => !options.WriteSelectedObjectsOnly))
                  .Map(static entry => (Name: entry.Key, Payload: fun(() => Fin.Succ(entry.Value))))).Strict();

    // --- [READS]

    public static IO<Unit> Read(RhinoDoc doc, Guid plugIn, BinaryArchiveReader reader, FileReadOptions options, Seq<DocumentData> data)
        => IO.lift(() => AttachedData.Dictionary(reader, plugIn))
            .Bind(root => Calls.Each(toSeq(root.Keys).Map(name => Opened(doc, plugIn, options, root, name, data.Find(row => string.Equals(row.Name, name, StringComparison.Ordinal))))))
            .Map(static _ => unit).Uninterrupted;

    private static IO<Unit> Opened(RhinoDoc doc, Guid plugIn, FileReadOptions options, ArchivableDictionary root, string name, Option<DocumentData> known)
        => when(known.Match(Some: row => row.Reads(options), None: () => options.OpenMode || options.NewMode),
                from stored in IO.lift(() => root.Required<ArchivableDictionary>(name))
                from restore in IO.lift(() => known.Match<Fin<Option<IO<Unit>>>>(Some: row => row.Restored(doc, stored), None: static () => Option<IO<Unit>>.None))
                from restored in restore.IfNone(unitIO)
                from kept in Kept(doc, plugIn).SwapIO(held => restore.IsSome ? held.Remove(name) : held.AddOrUpdate(name, stored))
                select unit).As()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, name, inner: error));

    protected static Atom<HashMap<string, ArchivableDictionary>> Kept(RhinoDoc doc, Guid plugIn)
        => doc.RuntimeData.GetValue((typeof(DocumentData), plugIn), static _ => Atom(HashMap<string, ArchivableDictionary>()));
}

public sealed record DocumentData<T>(
    DictionaryCodec<T> Codec, T Default, Func<RhinoDoc, FileWriteOptions, IO<T>> Held, Func<RhinoDoc, T, IO<Unit>> Restore)
    : DocumentData(Codec.Name) where T : notnull, IEquatable<T> {
    public IO<Unit> Writable(RhinoDoc doc)
        => IO.lift(() => Session.Product.Bind(plugIn => Kept(doc, plugIn).Value.Find(Name)
            .Match<Fin<Unit>>(Some: stored => Codec.Refusal(stored), None: static () => unit)));

    public IO<Option<T>> Read(File3dm file, Guid plugIn)
        => AttachedData.Read(file, plugIn, reader => IO.lift(() => AttachedData.Dictionary(reader, plugIn)))
            .Bind(roots => IO.lift(() => roots.Traverse(root => Codec.Read(root, Transform.Identity)).As().Map(static found => found.Somes().Head)));

    internal override IO<Option<Func<Fin<ArchivableDictionary>>>> Pending(RhinoDoc doc, FileWriteOptions options)
        => Held(doc, options).Map(held => Conversions.Present<Func<Fin<ArchivableDictionary>>>(!held.Equals(Default), () => Codec.ToDictionary(held)));

    internal override Fin<Option<IO<Unit>>> Restored(RhinoDoc doc, ArchivableDictionary stored)
        => Codec.FromDictionary(stored).Map(record => record switch {
            Envelope<T, ArchivableDictionary>.Decoded { Value: var value } => Some(Restore(doc, value)),
            Envelope<T, ArchivableDictionary>.Absent => Some(unitIO),
            Envelope<T, ArchivableDictionary>.Newer => Option<IO<Unit>>.None,
        });
}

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
