using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Content;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ContentSerializer(FileExtension FileExtension, RenderContentKind ContentKind, string EnglishDescription) {
    public Option<Func<FilePath, RenderContent?>> Read { get; init; }
    public Option<Func<FilePath, RenderContent, Option<CreatePreviewEventArgs>, IO<Unit>>> Write { get; init; }
    public Option<Func<FilePath, RenderContentKind, Option<RhinoDoc>, Seq<Func<RenderContent?>>>> Load { get; init; }

    public IO<Unit> Register => IO.lift(() => new DefinedContentSerializer(this)).Bind(static serializer => serializer.Registered);

    internal RenderContentSerializer Serializer => new DefinedContentSerializer(this);
}

public sealed record ContentData<T>(Guid Key, JsonTypeInfo<T> Format) where T : notnull {
    private IO<rasm_rhino_content_data_key> Keyed => IO.lift(() => Session.PlugIn.Map(plugIn => new rasm_rhino_content_data_key { plugin = plugIn.Id, key = Key }));

    public IO<Unit> Register
        => Keyed.Bind(key => IO.lift(() => Native.Value<byte>(Key, _ => HostNative.rasm_rhino_content_data_register(key))).OnMainThread).Map(static _ => unit);

    public unsafe IO<Option<T>> Read(RenderContent content)
        => from key in Keyed
           from bytes in IO.lift(() => Native.Rows<byte, byte>(Key, static unit => unit, rows => HostNative.rasm_rhino_content_data_read((void*)content.CppPointer, key, *rows), content)
               .Map(static bytes => Some(bytes))
               .BindFail(static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> { Reason: var reason } && reason == Some(RhinoReason.Missing)
                   ? Fin.Succ(Option<Seq<byte>>.None)
                   : Fin.Fail<Option<Seq<byte>>>(error))).OnMainThread
           from value in IO.lift(() => bytes.Traverse(held => DictionaryCodec.Decoded(Format.Type.Name, () => JsonSerializer.Deserialize(held.AsSpan(), Format))).As())
           select value;

    public unsafe IO<Unit> Write(RenderContent content, T value)
        => from key in Keyed
           from bytes in IO.lift(() => JsonSerializer.SerializeToUtf8Bytes(value, Format))
           from written in IO.lift(() => Native.Value<byte>(Key, _ => {
               fixed (byte* text = bytes) {
                   return HostNative.rasm_rhino_content_data_write((void*)content.CppPointer, key, text, (nuint)bytes.Length);
               }
           }, content)).OnMainThread
           select unit;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal sealed class DefinedContentSerializer(ContentSerializer row)
    : RenderContentSerializer(row.FileExtension.To()[1..], row.ContentKind, row.Read.IsSome, row.Write.IsSome) {

    // --- [REGISTRATION]

    public IO<Unit> Registered
        => IO.lift(static () => Session.PlugIn).Bind(plugIn => Products.Accepted(() => RegisterSerializer(plugIn.Id)))
            .Catch(error => IO.lift(() => Destroy(this)) >> IO.fail<Unit>(error))
            .As();

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern void Destroy(RenderContentSerializer serializer);

    // --- [DESCRIPTIONS]

    public override string EnglishDescription => row.EnglishDescription;

    public override string LocalDescription => LocalText.Of(row.EnglishDescription).Local;

    // --- [CALLBACKS]

    public override RenderContent? Read(string pathToFile)
        => Session.Run(row.Read.Traverse(read => OnFile(pathToFile, RhinoReason.Unreadable, file => Products.Transfer(() => read(file), static created =>
                IO.lift(() => Fault.Unless(Contents.RuntimeSerialNumber(created) > 0, RhinoReason.Invalid, created.Id)).Bind(_ => Contents.Kept(created))))).As())
            .IfFail(Option<RenderContent>.None)
            .ValueUnsafe();

    public override bool Write(string pathToFile, RenderContent renderContent, CreatePreviewEventArgs? previewArgs)
        => Session.Run(row.Write.Traverse(write => OnFile(pathToFile, RhinoReason.Unwritable, file => write(file, renderContent, Optional(previewArgs)))).As().Map(static written => written.IsSome))
            .IfFail(false);

    public override bool CanLoadMultiple() => row.Load.IsSome;

    public override bool LoadMultiple(RhinoDoc? doc, IEnumerable<string> fileNames, RenderContentKind contentKind, LoadMultipleFlags flags)
        => Session.Run(row.Load.Traverse(load => Products.Each(toSeq(fileNames).Map(path => OnFile(path, RhinoReason.Unreadable, file =>
                Products.Each(load(file, contentKind, Optional(doc)).Map(make => Products.Transfer(make, created =>
                    Contents.Kept(created).Bind(kept => IO.lift(() => Reported(flags)(kept, path, 0)))))))))).As().Map(static loaded => loaded.IsSome))
            .IfFail(false);

    // --- [STEPS]

    private Action<RenderContent, string, int> Reported(LoadMultipleFlags flags)
        => flags switch {
            LoadMultipleFlags.Normal => ReportContentAndFile,
            LoadMultipleFlags.Preload => ReportDeferredContentAndFile,
        };

    private static IO<T> OnFile<T>(string path, RhinoReason reason, Func<FilePath, IO<T>> run)
        => IO.lift(FilePath.From(path)).Bind(run).MapFail(error => Fault.Of(reason, path, inner: error));
}
