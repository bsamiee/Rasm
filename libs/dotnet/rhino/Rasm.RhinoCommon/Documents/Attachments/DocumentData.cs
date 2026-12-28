using Rasm.Storage.Documents;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Attachments;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record DocumentData {
    public abstract string Name { get; }

    public Func<FileReadOptions, bool> Reads { get; init; } = ReadsDocument;

    public Func<FileWriteOptions, bool> Writes { get; init; } = WritesDocument;

    private static bool ReadsDocument(FileReadOptions options) => options.OpenMode || options.NewMode;

    private static bool WritesDocument(FileWriteOptions options) => !options.WriteSelectedObjectsOnly;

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
              from pending in data.Filter(row => !kept.ContainsKey(row.Name) && row.Writes(options))
                  .MapM(row => row.Pending(doc, options).Map(found => found.Map(payload => (row.Name, Payload: payload))))
              let known = kept.IsEmpty ? null : data.ToLookup(static row => row.Name, StringComparer.Ordinal)
              select (pending.Somes() + toSeq(kept.AsIterable())
                  .Filter(entry => known?[entry.Key].FirstOrDefault()?.Writes(options) ?? WritesDocument(options))
                  .Map(static entry => (Name: entry.Key, Payload: fun(() => Fin.Succ(entry.Value))))).Strict();

    // --- [READS]

    public static IO<Unit> Read(RhinoDoc doc, Guid plugIn, BinaryArchiveReader reader, FileReadOptions options, Seq<DocumentData> data)
        => (from root in IO.lift(() => AttachedData.Dictionary(reader, plugIn))
            let known = data.ToLookup(static row => row.Name, StringComparer.Ordinal)
            from opened in Calls.Each(toSeq(root.Keys).Map(name => Opened(doc, plugIn, options, root, name, Optional(known[name].FirstOrDefault()))))
            select unit).Uninterrupted;

    private static IO<Unit> Opened(RhinoDoc doc, Guid plugIn, FileReadOptions options, ArchivableDictionary root, string name, Option<DocumentData> known)
        => when(known.Match(Some: row => row.Reads(options), None: () => ReadsDocument(options)),
                from stored in IO.lift(() => root.Required<ArchivableDictionary>(name))
                from restore in IO.lift(() => known.Match(Some: row => row.Restored(doc, stored), None: static () => Option<IO<Unit>>.None))
                from restored in restore.IfNone(unitIO)
                from kept in Kept(doc, plugIn).SwapIO(held => restore.IsSome ? held.Remove(name) : held.AddOrUpdate(name, stored))
                select unit).As()
            .MapFail(error => Fault.Of(RhinoReason.Unreadable, name, inner: error));

    protected static Atom<HashMap<string, ArchivableDictionary>> Kept(RhinoDoc doc, Guid plugIn)
        => doc.RuntimeData.GetValue((typeof(DocumentData), plugIn), static _ => Atom(HashMap<string, ArchivableDictionary>()));
}

public sealed record DocumentData<T>(
    DictionaryCodec<T> Codec, T Default, Func<RhinoDoc, FileWriteOptions, IO<T>> Held, Func<RhinoDoc, T, IO<Unit>> Restore)
    : DocumentData where T : notnull, IEquatable<T> {
    public override string Name => Codec.Name;

    public IO<Unit> Writable(RhinoDoc doc)
        => IO.lift(() => Session.Product.Bind(plugIn => Kept(doc, plugIn).Value.Find(Name)
            .Match<Fin<Unit>>(Some: stored => Codec.Refusal(stored), None: static () => unit)));

    public IO<Option<T>> Read(File3dm file, Guid plugIn)
        => AttachedData.Read(file, plugIn, reader => IO.lift(() => AttachedData.Dictionary(reader, plugIn)))
            .Bind(roots => IO.lift(() => roots.Traverse(root => Codec.Read(root, Transform.Identity)).As().Map(static found => found.Somes().Head)));

    internal override IO<Option<Func<Fin<ArchivableDictionary>>>> Pending(RhinoDoc doc, FileWriteOptions options)
        => Held(doc, options).Map(held => Conversions.Present(!held.Equals(Default), () => Codec.ToDictionary(held)));

    internal override Fin<Option<IO<Unit>>> Restored(RhinoDoc doc, ArchivableDictionary stored)
        => Codec.FromDictionary(stored).Map(record => record switch {
            Envelope<T, ArchivableDictionary>.Decoded { Value: var value } => Some(Restore(doc, value)),
            Envelope<T, ArchivableDictionary>.Absent => Some(unitIO),
            Envelope<T, ArchivableDictionary>.Newer => Option<IO<Unit>>.None,
        });
}
