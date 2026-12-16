using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Refresh { Cached, Check }

// --- [MODELS] --------------------------------------------------------------------------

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

    public static IO<Seq<WorksessionModel>> Models(RhinoDoc doc, Refresh refresh = Refresh.Check)
        => IO.lift(() => Conversions.Known(refresh).Map(mode => Conversions.Rows(doc.Worksession.GetModels(mode is Refresh.Check)))).OnMainThread;

    public static IO<RhinoDoc> Change(RhinoDoc doc, WorksessionChange change)
        => IO.lift(() => {
            Worksession session = doc.Worksession;
            Fin<Unit> Each<T>(Seq<T> items, Func<T, bool> apply) where T : notnull
                => Products.Each(items, (item, index) => Fault.Unless(apply(item), RhinoReason.Declined, item, index)).Map(static _ => unit);

            return change switch {
                WorksessionChange.Activate active => Conversions.Required(session.SetActiveModel(active.Model), subject: active.Model),
                WorksessionChange.Attach attach => Each(attach.Paths, path => session.Attach(path)).Map(_ => doc),
                WorksessionChange.Detach detach => Fault.Unless(session.Detach(detach.Models), RhinoReason.Declined, detach).Map(_ => doc),
                WorksessionChange.Update update => update.Models.Match(
                    Some: models => Each(models, session.Update),
                    None: () => Fault.Unless(session.UpdateAll(), RhinoReason.Declined, update)).Map(_ => doc),
                WorksessionChange.Save save => Fault.Unless(save.Path.Match(Some: target => session.SaveAs(target), None: session.Save),
                    RhinoReason.Declined, save).Map(_ => doc),
            };
        }).OnMainThread;

    public static IO<Option<string>> LockedBy(FilePath model) => IO.lift(() => Conversions.Present(Worksession.GetLockInformation(model)));

    // --- [FILES]

    public static IO<T> Use<T>(FilePath path, Func<WorksessionFile, IO<T>> body)
        => use(path.Existing.Bind(static held => IO.lift(() => Optional(WorksessionFile.Read(held)).ToFin(Fault.Of(RhinoReason.Unreadable, held)))))
            .Bind(body).Bracket();

    public static IO<T> Edit<T>(FilePath path, Func<WorksessionFile, IO<T>> edit, Option<int> version = default)
        => IO.lift(Fault.Unless(version.ForAll(static value => value >= 0), RhinoReason.OutOfRange, version))
            .Bind(_ => Use(path, (WorksessionFile file) =>
                from value in edit(file)
                from bytes in IO.lift(Fin<byte[]> () => Optional(file.ToByteArray(version.IfNone(WorksessionFile.CurrentVersion)))
                    .Filter(static data => data.Length > 0).ToFin(Fault.Of(RhinoReason.Unwritable, (path, version))))
                from published in FilePublication.Write(path, stream => IO.liftVAsync(environment => stream.WriteAsync(bytes, environment.Token).ToUnit()))
                select value));
}
