using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Document.Files;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Content;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SerializerRow(FileExtension FileExtension, RenderContentKind ContentKind, string EnglishDescription) {
    public Option<Func<string, RenderContent?>> Read { get; init; }
    public Option<Func<string, RenderContent, Option<CreatePreviewEventArgs>, IO<Unit>>> Write { get; init; }
    public Option<Func<string, RenderContentKind, Option<RhinoDoc>, Seq<Func<RenderContent?>>>> Load { get; init; }

    public IO<Unit> Register => IO.lift(() => new DefinedContentSerializer(this)).Bind(static serializer => serializer.Registered);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class DefinedContentSerializer(SerializerRow row)
    : RenderContentSerializer(((string)row.FileExtension).TrimStart(Document.Files.FileExtension.Mark), row.ContentKind, row.Read.IsSome, row.Write.IsSome) {

    // --- [REGISTRATION]

    public IO<Unit> Registered
        => Products.Accepted(() => RegisterSerializer(Session.PlugIn.Id)).Catch(error => IO.lift(() => Destroy(this)) >> IO.fail<Unit>(error)).As();

    // --- [DESCRIPTIONS]

    public override string EnglishDescription => row.EnglishDescription;

    public override string LocalDescription => LocalText.Of(row.EnglishDescription).Local;

    // --- [CALLBACKS]

    public override RenderContent? Read(string pathToFile)
        => Session.Run(
            row.Read.Traverse(read => OnFile(pathToFile, RhinoReason.Unreadable, Products.Transfer(() => read(pathToFile), static created =>
                    IO.lift(() => Fault.Unless(Contents.RuntimeSerialNumber(created) > 0, RhinoReason.Invalid, created.Id).Map(_ => Contents.AutoDeleting(created, autoDelete: false))))))
                .As().Map(static held => held.ValueUnsafe()),
            failed: null);

    public override bool Write(string pathToFile, RenderContent renderContent, CreatePreviewEventArgs? previewArgs)
        => Session.Run(
            row.Write.Traverse(write => OnFile(pathToFile, RhinoReason.Unwritable, write(pathToFile, renderContent, Optional(previewArgs)))).As().Map(static written => written.IsSome),
            failed: false);

    public override bool CanLoadMultiple() => row.Load.IsSome;

    public override bool LoadMultiple(RhinoDoc? doc, IEnumerable<string> fileNames, RenderContentKind contentKind, LoadMultipleFlags flags) {
        Action<RenderContent, string, int> report = flags switch {
            LoadMultipleFlags.Preload => ReportDeferredContentAndFile,
            LoadMultipleFlags.Normal => ReportContentAndFile,
        };
        return Session.Run(
            row.Load.Traverse(load => Products.Each(toSeq(fileNames).Map(path => OnFile(path, RhinoReason.Unreadable, Products.Each(load(path, contentKind, Optional(doc)).Map(make =>
                    Products.Transfer(make, created => IO.lift(() => report(Contents.AutoDeleting(created, autoDelete: false), path, 0)))))))))
                .As().Map(static loaded => loaded.IsSome),
            failed: false);
    }

    // --- [STEPS]

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern void Destroy(RenderContentSerializer serializer);

    private static IO<T> OnFile<T>(string path, RhinoReason reason, IO<T> run) => run.MapFail(error => Fault.Of(reason, path, inner: error));
}
