using System.Drawing;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [MODELS] --------------------------------------------------------------------------

public closed record WorksessionChange {
    public sealed record Attach(Seq<FilePath> Paths) : WorksessionChange;

    public sealed record Detach(Seq<uint> Models) : WorksessionChange;

    public sealed record Update(Option<Seq<uint>> Models = default) : WorksessionChange;

    public sealed record Activate(uint Model) : WorksessionChange;

    public sealed record Save(Option<FilePath> Path = default) : WorksessionChange;
}

public sealed record WorksessionInfo(uint Document, Option<FilePath> Path, Option<string> Name, Seq<WorksessionModel> Models);

public sealed record WorksessionLayerState(
    bool Visible,
    bool Locked,
    Color Color,
    Option<Color> PlotColor = default,
    double PlotWeight = 0d,
    bool ModelVisible = true,
    bool VisibleInNewDetails = true,
    bool Expanded = true);

public sealed record WorksessionLayerOverride(Guid LayerId, WorksessionLayerState FileValues, WorksessionLayerState WorksessionValues);

public sealed record WorksessionModelSpec(
    string FullPath,
    Option<string> RelativePath = default,
    bool IsActive = false,
    Option<WorksessionLayerState> ParentLayer = default,
    Seq<WorksessionLayerOverride> LayerOverrides = default);

public sealed record WorksessionDocument(Seq<WorksessionModelSpec> Models, int Version = 0);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Worksessions {

    // --- [SESSIONS]

    public static IO<Seq<WorksessionModel>> Models(RhinoDoc doc, bool checkForUpdates = true) => IO.lift(() => Conversions.Rows(doc.Worksession.GetModels(checkForUpdates))).OnMainThread;

    public static IO<WorksessionInfo> Info(RhinoDoc doc, bool checkForUpdates = true) => IO.lift(() => Snapshot(doc, checkForUpdates)).OnMainThread;

    public static IO<Seq<WorksessionInfo>> Catalog
        => IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments(includeHeadless: true)).Map(static doc => Snapshot(doc, checkForUpdates: false))).OnMainThread;

    public static IO<RhinoDoc> Open(FilePath path)
        => path.Existing.Bind(static held => IO.lift(() => Conversions.Required(Worksession.Open(held), subject: held)).OnMainThread);

    public static IO<int> Attach(RhinoDoc doc, Seq<FilePath> paths)
        => paths.IsEmpty
            ? IO.pure(0)
            : IO.lift(() => doc.Worksession.Attach(paths.Map(static path => path.To()))).OnMainThread;

    public static IO<RhinoDoc> Change(RhinoDoc doc, WorksessionChange change)
        => IO.lift(() => {
            Worksession session = doc.Worksession;
            return change switch {
                WorksessionChange.Activate active => Conversions.Required(session.SetActiveModel(active.Model), subject: active.Model),
                WorksessionChange.Attach attach => attach.Paths.IsEmpty
                    ? doc
                    : Fault.Unless(session.Attach(attach.Paths.Map(static path => path.To())) == attach.Paths.Count, RhinoReason.Declined, attach).Map(_ => doc),
                WorksessionChange.Detach detach => Fault.Unless(session.Detach(detach.Models), RhinoReason.Declined, detach).Map(_ => doc),
                WorksessionChange.Update update => update.Models.Match(
                    Some: models => Calls.Each(models, (model, index) => Fault.Unless(session.Update(model), RhinoReason.Declined, model, index)).Map(static _ => unit),
                    None: () => Fault.Unless(session.UpdateAll(), RhinoReason.Declined, update)).Map(_ => doc),
                WorksessionChange.Save save => Fault.Unless(save.Path.Match(Some: target => session.SaveAs(target), None: session.Save),
                    RhinoReason.Declined, save).Map(_ => doc),
            };
        }).OnMainThread;

    public static IO<Option<string>> LockedBy(FilePath model) => Archives.OffThread(IO.lift(() => Conversions.Present(Worksession.GetLockInformation(model))));

    // --- [FILES]

    public static IO<T> Use<T>(FilePath path, Func<WorksessionFile, IO<T>> body)
        => use(Archives.OffThread(path.Existing.Bind(static held => IO.lift(() => Optional(WorksessionFile.Read(held)).ToFin(Fault.Of(RhinoReason.Unreadable, held))))))
            .Bind(body)
            .Bracket();

    public static IO<T> Edit<T>(FilePath path, Func<WorksessionFile, IO<T>> edit, Option<int> version = default)
        => IO.lift(Fault.Unless(version.ForAll(static value => value >= 0), RhinoReason.OutOfRange, version))
            .Bind(_ => Use(path, file =>
                from value in edit(file)
                from bytes in Archives.OffThread(IO.lift(Fin<byte[]> () => Optional(file.ToByteArray(version.IfNone(WorksessionFile.CurrentVersion)))
                    .Filter(static data => data.Length > 0).ToFin(Fault.Of(RhinoReason.Unwritable, (path, version)))))
                from published in FilePublication.Write(path, stream => IO.liftVAsync(environment => stream.WriteAsync(bytes, environment.Token).ToUnit()))
                select value));

    public static IO<WorksessionDocument> ReadFile(FilePath path)
        => Use(path, static file => IO.lift(() => {
            System.Collections.Generic.List<WorksessionModelSpec> models = [];
            for (int i = 0; i < file.ModelCount; i++) {
                using WorksessionFileModel model = file.GetModel(i);
                using WorksessionFileLayerValues? parentValues = file.Version > 4 ? model.GetParentLayerValues() : null;
                System.Collections.Generic.List<WorksessionLayerOverride> overrides = [];
                for (int j = 0; j < model.LayerOverrideCount; j++) {
                    using WorksessionFileLayerOverride item = model.GetLayerOverride(j);
                    using WorksessionFileLayerValues fileValues = item.GetFileValues();
                    using WorksessionFileLayerValues wsValues = item.GetWorksessionValues();
                    overrides.Add(new WorksessionLayerOverride(item.LayerId, FromNativeValues(fileValues), FromNativeValues(wsValues)));
                }

                models.Add(new WorksessionModelSpec(
                    model.FullPath,
                    Conversions.Present(model.RelativePath),
                    model.IsActive,
                    Optional(parentValues).Map(FromNativeValues),
                    toSeq(overrides).Strict()));
            }

            return new WorksessionDocument(toSeq(models).Strict(), file.Version);
        }));

    public static IO<Unit> WriteFile(FilePath path, WorksessionDocument document, Option<int> version = default) {
        int chosen = version.IfNone(document.Version is 0 ? WorksessionFile.CurrentVersion : document.Version);
        return IO.lift(Fault.Unless(chosen >= 0, RhinoReason.OutOfRange, chosen))
            .Bind(_ => Archives.OffThread(IO.lift(Fin<byte[]> () => {
                using WorksessionFile file = new();
                foreach (WorksessionModelSpec spec in document.Models) {
                    using WorksessionFileModel model = new(spec.FullPath) {
                        IsActive = spec.IsActive,
                        RelativePath = Conversions.Unset(spec.RelativePath),
                    };
                    _ = spec.ParentLayer.Iter(parent => {
                        using WorksessionFileLayerValues values = new();
                        ApplyLayerValues(values, parent);
                        model.SetParentLayerValues(values);
                    });
                    foreach (WorksessionLayerOverride item in spec.LayerOverrides) {
                        using WorksessionFileLayerOverride entry = new() { LayerId = item.LayerId };
                        using WorksessionFileLayerValues fileValues = new();
                        using WorksessionFileLayerValues wsValues = new();
                        ApplyLayerValues(fileValues, item.FileValues);
                        ApplyLayerValues(wsValues, item.WorksessionValues);
                        entry.SetFileValues(fileValues);
                        entry.SetWorksessionValues(wsValues);
                        model.AddLayerOverride(entry);
                    }

                    file.AddModel(model);
                }

                return Optional(file.ToByteArray(chosen))
                    .Filter(static data => data.Length > 0)
                    .ToFin(Fault.Of(RhinoReason.Unwritable, (path, Version: chosen)));
            })))
            .Bind(bytes => FilePublication.Write(path, stream => IO.liftVAsync(environment => stream.WriteAsync(bytes, environment.Token).ToUnit())));
    }

    // --- [HELPERS]

    private static WorksessionInfo Snapshot(RhinoDoc doc, bool checkForUpdates) {
        Worksession session = doc.Worksession;
        return new(
            doc.RuntimeSerialNumber,
            Conversions.Present(session.FileName).Bind(static path => FilePath.From(path).ToOption()),
            Conversions.Present(session.Name),
            Conversions.Rows(session.GetModels(checkForUpdates)));
    }

    private static WorksessionLayerState FromNativeValues(WorksessionFileLayerValues values) {
        using Layer layer = values.GetLayer();
        return new(
            values.Visible,
            values.Locked,
            values.Color,
            Conversions.Present(layer.PlotColor),
            layer.PlotWeight,
            layer.ModelIsVisible,
            layer.PerViewportIsVisibleInNewDetails,
            layer.IsExpanded);
    }

    private static void ApplyLayerValues(WorksessionFileLayerValues values, WorksessionLayerState state) {
        (values.Visible, values.Locked, values.Color) = (state.Visible, state.Locked, state.Color);
        using Layer layer = new() {
            PlotWeight = state.PlotWeight,
            ModelIsVisible = state.ModelVisible,
            PerViewportIsVisibleInNewDetails = state.VisibleInNewDetails,
            IsExpanded = state.Expanded,
        };
        layer.DeletePlotColor();
        _ = state.PlotColor.Iter(color => layer.PlotColor = color);
        values.SetLayer(layer);
    }
}
