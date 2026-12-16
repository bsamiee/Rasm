using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record WorksessionChange {
    public sealed record Attach(Seq<FilePath> Paths) : WorksessionChange;

    public sealed record Detach(Seq<uint> Models) : WorksessionChange;

    public sealed record Update(Option<Seq<uint>> Models = default) : WorksessionChange;

    public sealed record Activate(uint Model) : WorksessionChange;

    public sealed record Save(Option<FilePath> Path = default) : WorksessionChange;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Worksessions {

    // --- [SESSIONS]

    public static IO<Seq<WorksessionModel>> Models(RhinoDoc doc, bool checkUpdates = true) => IO.lift(() => Conversions.Rows(doc.Worksession.GetModels(checkUpdates))).OnMainThread;

    public static IO<RhinoDoc> Change(RhinoDoc doc, WorksessionChange change)
        => (change switch {
            WorksessionChange.Attach { Paths: var paths } => IO.lift(() => Fault.Unless(
                    doc.Worksession.Attach(paths.Map(static path => path.To())) >= paths.Count, RhinoReason.Declined, paths))
                .Map(_ => doc),
            WorksessionChange.Detach { Models: var models } => Products.Accepted(() => doc.Worksession.Detach(models)).Map(_ => doc),
            WorksessionChange.Update { Models: var models } => models.Match(
                    Some: held => IO.lift(() => Products.Each(held, (model, index) => Fault.Unless(doc.Worksession.Update(model), RhinoReason.Declined, model, index))).Map(static _ => unit),
                    None: () => Products.Accepted(() => doc.Worksession.UpdateAll()))
                .Map(_ => doc),
            WorksessionChange.Activate { Model: var model } => IO.lift(() => Conversions.Required(doc.Worksession.SetActiveModel(model))),
            WorksessionChange.Save { Path: var path } => Products.Accepted(() => path.Match(
                    Some: target => doc.Worksession.SaveAs(target),
                    None: () => doc.Worksession.Save()))
                .Map(_ => doc),
        }).OnMainThread;

    public static IO<Option<string>> LockedBy(FilePath model) => IO.lift(() => Conversions.Present(Worksession.GetLockInformation(model)));

    // --- [FILES]

    public static IO<T> Use<T>(FilePath path, Func<WorksessionFile, IO<T>> body)
        => path.Existing
            .Bind(static held => use(IO.lift(() => Optional(WorksessionFile.Read(held)).ToFin(Fault.Of(RhinoReason.Unreadable, held)))))
            .Bind(body)
            .Bracket();

    public static IO<T> Edit<T>(FilePath path, Func<WorksessionFile, IO<T>> edit, Option<int> version = default)
        => Use(path, file =>
            from value in edit(file)
            from bytes in IO.lift(() => version.Match(Some: held => file.ToByteArray(held), None: () => file.ToByteArray()))
            from published in FilePublication.Write(path, stream => IO.liftAsync(environment => stream.WriteAsync(bytes, environment.Token).AsTask().ToUnit()))
            select value);
}
