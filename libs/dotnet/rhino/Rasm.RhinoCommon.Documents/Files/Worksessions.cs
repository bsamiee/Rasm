using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Worksessions {
    public static IO<Seq<WorksessionModel>> Attach(RhinoDoc doc, params Seq<FilePath> models)
        => (from present in models.MapM(static model => model.Existing)
            from prior in IO.lift(() => toHashSet(Models(doc).Map(static model => model.SerialNumber)))
            let added = IO.lift(() => Models(doc).Filter(model => !prior.Contains(model.SerialNumber)).Strict())
            from attached in IO.lift(() => Calls.Each(present, (model, index) => Fault.Unless(doc.Worksession.Attach(model.To()), RhinoReason.Declined, model, index)))
                .Ensuring(outcome => when(outcome.IsFail, added.Bind(rows => unless(rows.IsEmpty,
                    Calls.Accepted(() => doc.Worksession.Detach(rows.Map(static model => model.SerialNumber))))).As()).As())
            from models in added
            select models).OnMainThread;

    private static Seq<WorksessionModel> Models(RhinoDoc doc) => Conversions.Rows(doc.Worksession.GetModels(checkForUpdates: false));

    public static IO<T> Use<T>(FilePath path, Func<WorksessionFile, IO<T>> body)
        => use(Archives.OffThread(path.Existing.Bind(static held => IO.lift(() => Optional(WorksessionFile.Read(held)).ToFin(Fault.Of(RhinoReason.Unreadable, held))))))
            .Bind(body)
            .Bracket();

    public static IO<T> Edit<T>(FilePath path, Func<WorksessionFile, IO<T>> edit, Option<int> version = default) {
        Func<WorksessionFile, IO<T>> publish = file =>
            from value in edit(file)
            from bytes in Archives.OffThread(IO.lift(Fin<byte[]> () => Optional(file.ToByteArray(version.IfNone(WorksessionFile.CurrentVersion)))
                .Filter(static data => data.Length > 0).ToFin(Fault.Of(RhinoReason.Unwritable, (path, version)))))
            from published in FilePublication.Write(path, stream => IO.liftVAsync(environment => stream.WriteAsync(bytes, environment.Token).ToUnit()))
            select value;
        return IO.lift(Fault.Unless(version.ForAll(static value => value >= 0), RhinoReason.OutOfRange, version))
            .Bind(_ => Archives.OffThread(IO.lift(() => File.Exists(path))))
            .Bind(exists => exists ? Use(path, publish) : use(static () => new WorksessionFile()).Bind(publish).Bracket());
    }
}
