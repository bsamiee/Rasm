using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ContentSerializer(FileExtension FileExtension, RenderContentKind ContentKind, string EnglishDescription) {
    public Option<Func<FilePath, RenderContent?>> Read { get; init; }
    public Option<Func<FilePath, RenderContent, Option<CreatePreviewEventArgs>, IO<Unit>>> Write { get; init; }
    public Option<Func<FilePath, RenderContentKind, Option<RhinoDoc>, RenderContentSerializer.LoadMultipleFlags, Seq<Func<RenderContent?>>>> Load { get; init; }

    public unsafe IO<Unit> Register
        => (from product in IO.lift(static () => Session.Product)
            from taken in IO.lift(() => Native.Available
                ? Native.Value<bool>(FileExtension, registered =>
                    Native.Sent(FileExtension.Name, suffix => HostNative.rhino_content_serializer_read(suffix, registered)))
                : false)
            from registered in IO.lift(() => Fault.Unless(!taken && Serializer.RegisterSerializer(product), RhinoReason.Repeated, FileExtension))
            select unit).OnMainThread;

    internal RenderContentSerializer Serializer => new DefinedContentSerializer(this);
}

public sealed record ContentData<T>(Guid Key, JsonTypeInfo<T> Format) where T : notnull {
    private IO<rhino_content_data_key> Keyed => IO.lift(() => Session.Product.Map(product => new rhino_content_data_key { plugin = product, key = Key }));

    public IO<Unit> Register => Keyed.Bind(key => IO.lift(() => Native.Value<byte>(Key, _ => HostNative.rhino_content_data_register(key))).OnMainThread).Map(static _ => unit);

    public IO<Option<T>> Read(RenderContent content)
        => from key in Keyed
           from bytes in Held(content, key)
           from value in IO.lift(() => bytes.Traverse(held => DictionaryCodec.Decoded(Format.Type.Name, () => JsonSerializer.Deserialize(held.AsSpan(), Format))).As())
           select value;

    public IO<Unit> Write(RenderContent content, T value) => IO.lift(() => toSeq(JsonSerializer.SerializeToUtf8Bytes(value, Format))).Bind(bytes => Stored(content, Some(bytes)));

    public IO<Unit> Remove(RenderContent content) => Stored(content, None);

    private IO<Unit> Stored(RenderContent content, Option<Seq<byte>> bytes)
        => (from key in Keyed
            from owner in IO.lift(() => Optional(content.DocumentOwner))
            from stored in owner.Match(
                Some: doc => Contents.Restorable(doc, content, Held(content, key), Put(content, key, bytes), (target, prior) => Put(target, key, prior)),
                None: () => Put(content, key, bytes))
            select stored).OnMainThread;

    private static unsafe IO<Option<Seq<byte>>> Held(RenderContent content, rhino_content_data_key key)
        => IO.lift(() => Native.Rows<byte, byte>(key.key, identity, rows => HostNative.rhino_content_data_read((CRhRdkContent*)content.CppPointer, key, *rows), content).Map(static bytes => Some(bytes))
            .BindFail(static error => error.Only(RhinoReason.Missing) ? Option<Seq<byte>>.None : error)).OnMainThread;

    private static unsafe IO<Unit> Put(RenderContent content, rhino_content_data_key key, Option<Seq<byte>> bytes)
        => IO.lift(() => Native.Value<byte>(key.key, _ => bytes.Match(
            Some: held => Native.Pinned<byte, rhino_status>(held.ToArray(), data => HostNative.rhino_content_data_write((CRhRdkContent*)content.CppPointer, key, data, (nuint)held.Count)),
            None: () => HostNative.rhino_content_data_remove((CRhRdkContent*)content.CppPointer, key)), content)).Map(static _ => unit).OnMainThread;
}

internal sealed class DefinedContentSerializer(ContentSerializer row)
    : RenderContentSerializer(row.FileExtension.Name, row.ContentKind, row.Read.IsSome || row.Load.IsSome, row.Write.IsSome) {

    // --- [DESCRIPTIONS]

    public override string EnglishDescription => row.EnglishDescription;

    public override string LocalDescription => LocalText.Of(row.EnglishDescription).Local;

    // --- [CALLBACKS]

    [UnsafeAccessor(UnsafeAccessorKind.Field)]
    private static extern ref int RuntimeSerialNumber(RenderContent content);

    public override RenderContent? Read(string pathToFile)
        => Session.Run(row.Read.Traverse(read => OnFile(pathToFile, RhinoReason.Unreadable, file => Scopes.Transfer(() => read(file), static created =>
            IO.lift(() => Fault.Unless(RuntimeSerialNumber(created) > 0 && created.CppPointer != nint.Zero, RhinoReason.Invalid, created.Id).Map(_ => {
                Contents.SetOwnership(created, owned: false);
                return created;
            }))))).As()).IfFail(Option<RenderContent>.None).ValueUnsafe();

    public override bool Write(string pathToFile, RenderContent renderContent, CreatePreviewEventArgs? previewArgs)
        => Session.Run(row.Write.Traverse(write => OnFile(pathToFile, RhinoReason.Unwritable, file => write(file, renderContent, Optional(previewArgs)))).As()
                .Map(static written => written.IsSome))
            .IfFail(alternative: false);

    public override bool CanLoadMultiple() => row.Load.IsSome;

    public override bool LoadMultiple(RhinoDoc? doc, IEnumerable<string> fileNames, RenderContentKind contentKind, LoadMultipleFlags flags) {
        return Session.Run(row.Load.Match(
            Some: load => from report in IO.lift(() => Reported(flags))
                          from loaded in Calls.Each(toSeq(fileNames).Map(path => OnFile(path, RhinoReason.Unreadable, file =>
                              Calls.Each(load(file, contentKind, Optional(doc), flags).Map(make => Scopes.Transfer(make, created => Handoff(created, path, report)))))))
                          select true,
            None: static () => IO.pure(value: false))).IfFail(alternative: false);

        static IO<Unit> Handoff(RenderContent content, string path, Action<RenderContent, string, int> report) => IO.lift(() => {
            report(content, path, 0);
            Contents.SetOwnership(content, owned: false);
        });
    }

    private Fin<Action<RenderContent, string, int>> Reported(LoadMultipleFlags flags)
        => Conversions.Known(flags).Map(Action<RenderContent, string, int> (known) => known switch {
            LoadMultipleFlags.Normal => ReportContentAndFile,
            LoadMultipleFlags.Preload => ReportDeferredContentAndFile,
        });

    private static IO<T> OnFile<T>(string path, RhinoReason reason, Func<FilePath, IO<T>> run) => IO.lift(FilePath.From(path)).Bind(run).MapFail(error => Fault.Of(reason, path, inner: error));
}
