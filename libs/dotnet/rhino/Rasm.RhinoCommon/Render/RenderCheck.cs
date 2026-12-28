using System.ComponentModel;
using System.Drawing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.PlugIns;
using Rhino.Render;
using SuperLinq;

namespace Rasm.RhinoCommon.Render;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Renders to be made of a model and where their pictures go, looked over before the first one starts")]
public sealed record RenderPlan(RhinoDoc Document, Seq<RenderJob> Jobs, Seq<FileOutput> Outputs = default) {
    [Description("Views a person compares the renders with")]
    public ViewportSet Views { get; init; } = ViewportTarget.Active;
    public long Reserve { get; init; } = 256L << 20;
    public long Required { get; init; }
    public double MemoryShare { get; init; } = 0.8d;

    [Description("Whether the render runs with nobody at the machine, so whatever asks a person first stops it")]
    public bool Unattended { get; init; }

    private Func<RhinoDoc, IO<LinkClosure>> ReadLinks { get; init; } = OpenLinks;
    private Func<RhinoDoc, IO<DefinitionGraph>> ReadDefinitions { get; init; } = DefinitionGraph.Read;

    public IO<LinkClosure> Linked => ReadLinks(Document);
    public IO<DefinitionGraph> Definitions => ReadDefinitions(Document);

    [Description("What stands in the way of the renders, and what will look wrong in them. The standard checks where none are named")]
    public IO<Seq<RenderFinding>> Check(Option<Seq<RenderCheck>> checks = default)
        => IO.lift(() => this with { ReadLinks = Shared(OpenLinks), ReadDefinitions = Shared(DefinitionGraph.Read) })
            .Bind(plan => checks.IfNone(static () => RenderCheck.Standard).MapM(check => check.Find(plan))).Map(static found => found.Flatten().Strict());

    private static IO<LinkClosure> OpenLinks(RhinoDoc doc) => Links.Closure(new LinkedModel.Opened(doc.RuntimeSerialNumber));

    private static Func<RhinoDoc, IO<T>> Shared<T>(Func<RhinoDoc, IO<T>> read) where T : notnull {
        Atom<HashMap<uint, Fin<T>>> results = Atom(HashMap<uint, Fin<T>>());
        return doc => from held in results.ValueIO
                      let serial = doc.RuntimeSerialNumber
                      from result in held.Find(serial).Match(Some: IO.pure, None: () =>
                          read(doc).Try().Run().As().Bind(value => results.SwapIO(rows => rows.AddOrUpdate(serial, value)).Map(value)))
                      from value in IO.lift(result)
                      select value;
    }
}

[Description("One thing found before a render: why, what it concerns and what mends it")]
public sealed record RenderFinding(Error Reason, [property: Description("Whether the renders cannot be made as long as it stands")] bool Refuses = false) {
    public Option<string> Asset { get; init; }
    public Option<string> Owner { get; init; }
    public Option<(string Caption, IO<Unit> Run)> Remedy { get; init; }
    public Seq<int> Jobs { get; init; }
    public Seq<Guid> Objects { get; init; }

    [Description("Fails with every reason that refuses the renders")]
    public static Fin<Unit> Accepted(Seq<RenderFinding> found)
        => found.Filter(static row => row.Refuses).Map(static row => row.Reason) switch {
            { IsEmpty: true } => unit,
            var refusals => Error.Many(refusals),
        };
}

[Description("Looks a plan over for one kind of trouble")]
public sealed record RenderCheck(Func<RenderPlan, IO<Seq<RenderFinding>>> Find) {

    // --- [JOBS]

    public static RenderCheck RendererInstalled { get; } = Renderers(static (id, jobs) => IO.pure(Conversions.Present(
        !PlugIn.PlugInExists(id, out bool _, out bool _),
        Refused(RhinoReason.Missing, id) with {
            Remedy = Conversions.Present(jobs.Exists(static job => job.Renderer is null),
                (LocalText.Of("Render with Rhino Render").Local, CyclesSettings.PlugInId.Bind(static plugIn => Renderer.Chosen.Write(plugIn)))),
        })));

    public static RenderCheck ViewExists { get; } = Each(static (plan, job, index) => job.View.Match(
        Some: view => view.Exists(plan.Document).Map(exists => Conversions.Present(!exists, Refused(RhinoReason.Missing, view, index)).ToSeq()),
        None: static () => IO.pure(Seq<RenderFinding>())));

    public static RenderCheck OverscanPossible { get; } = Each(static (_, job, index) => IO.pure(Conversions.Present(
        job.Overscan > 0d && job.View.Exists(static view => view.Source is RenderSettings.RenderingSources.SnapShot),
        Refused(RhinoReason.Unsupported, (job.View, job.Overscan), index)).ToSeq()));

    public static RenderCheck SizeValid { get; } = Each(static (plan, job, index) => job.Extent(plan.Document)
        .Map(size => Conversions.Present(size is not { Width: > 0, Height: > 0 }, Refused(RhinoReason.OutOfRange, size, index)).ToSeq())
        | @catch(Reported, error => IO.pure(Seq(Refused(RhinoReason.OutOfRange, (job.Size, job.Region), index, error)))));

    // --- [OUTPUTS]

    public static RenderCheck OutputWritable { get; } = Outputs(static (_, rows) => rows.Bind(static row => row.Folder.Match(
        Succ: folder => row.Nearest.Exists(static existing => !existing.Attributes.HasFlag(FileAttributes.ReadOnly)) switch {
            true => Seq<RenderFinding>(),
            false => Seq(Refused(RhinoReason.Unwritable, folder)),
        },
        Fail: error => Seq(Refused(RhinoReason.Unwritable, row.Output.Folder, None, error)))));

    public static RenderCheck RhinoIdle { get; } = Renderers(static (id, _) => RenderSession.Latest(id)
        .Bind(static found => found.Traverse(static session => session.State).As())
        .Map(state => state.Filter(static held => held.Runs).Map(held => Refused(RhinoReason.Taken, (id, held.Status)))));

    public static RenderCheck Space { get; } = Outputs(static (plan, rows) => rows.Choose(row =>
        from folder in row.Folder.ToOption()
        from existing in row.Nearest
        from free in Try.lift(() => new DriveInfo(existing.FullName).AvailableFreeSpace).Run().ToOption()
        let required = long.CreateSaturating((Int128)plan.Reserve + plan.Required)
        where plan.Reserve < 0 || plan.Required < 0 || free < required
        select Refused(RhinoReason.Unwritable, (folder, free, required))));

    // --- [LINKS]

    public static RenderCheck LinksReadable { get; } = Linked(static (plan, links, graph) =>
        links.Broken.Map(broken => Linked(plan.Document, links, graph, broken.Link,
            Refused(RhinoReason.Unreadable, (broken.Link.Name, Stored(broken.Link.Target)), None, broken.Error)))
        + links.Graph.Components.Cyclic.Map(cycle => {
            RenderFinding failure = Refused(RhinoReason.Unreadable, cycle.Choose(Stored));
            return cycle.Head.Bind(model => toSeq(links.Graph.InEdges(model)).Find(edge => cycle.Exists(source => source == edge.Source)))
                .Map(edge => Linked(plan.Document, links, graph, edge, failure)).IfNone(failure);
        }));

    public static RenderCheck LinksCurrent { get; } = Linked(static (plan, links, graph) =>
        links.Stale.Map(stale => Linked(plan.Document, links, graph, stale, Found(RhinoReason.Mismatched, (stale.Name, Stored(stale.Target)))))
        + links.Mismatched.Map(row => Linked(plan.Document, links, graph, row.Link,
            Found(RhinoReason.Mismatched, (row.Link.Name, row.Link.UnitSystem, Stored(row.Link.Target), row.FileUnit))))
        + Conversions.Present(
            links.Graph.EdgeCount > 0 && plan.Document.LinkedInstanceDefinitionUpdate is LinkedInstanceDefinitionUpdateStyle.Prompt,
            Found(RhinoReason.Declined, LinkedInstanceDefinitionUpdateStyle.Prompt) with {
                Refuses = plan.Unattended,
                Remedy = (LocalText.Of("Update linked blocks without asking").Local,
                    IO.lift(() => ignore(plan.Document.LinkedInstanceDefinitionUpdate = LinkedInstanceDefinitionUpdateStyle.AlwaysUpdate))),
            }).ToSeq());

    [Description("Files a copy of the model in a folder leaves behind, and whether that folder has room for the copy")]
    public static RenderCheck CopiedTo(OutputFolder folder)
        => new(plan =>
            from links in plan.Linked
            from textures in IO.lift(() => Conversions.Rows(plan.Document.Materials)
                .Filter(static material => !material.IsDeleted && material.RenderMaterialInstanceId == Guid.Empty)
                .Bind(static material => Conversions.Rows(material.GetTextures()))
                .Choose(static texture => {
                    using (texture) return Conversions.Present(texture.FileName);
                }).Strict()).OnMainThread
            from file in DocumentFileMetrics.Read(plan.Document)
            let copy = plan with { Outputs = [new FileOutput(folder, new Stem.DocumentName())], Reserve = 0L, Required = file.FileLength.IfNone(0L) }
            from writable in OutputWritable.Find(copy)
            from space in Space.Find(copy)
            select (textures + toSeq(links.Graph.Edges).Choose(static link => Stored(link.Target))).Distinct()
                .Map(path => new RenderFinding(
                    Error.New(LocalText.Of("{0} stays outside the copy of the model", Path.GetFileName(path)).Local, Fault.Of(RhinoReason.Unavailable, path))) {
                    Remedy = (LocalText.Of("Copy it beside the model").Local, Brought(plan.Document, folder, path)),
                }) + writable + space);

    private static IO<Unit> Brought(RhinoDoc doc, OutputFolder folder, string path)
        => from target in IO.lift(() => folder.Of(doc.SavedFile)).OnMainThread
           from file in IO.lift(FilePath.From(Path.Join(target.To(), Path.GetFileName(path))))
           from copied in FilePublication.Write(file, written =>
               use(() => new FileStream(path, new FileStreamOptions { Mode = FileMode.Open, Access = FileAccess.Read, Options = FileOptions.Asynchronous }))
                   .Bind(input => IO.liftAsync(env => input.CopyToAsync(written, env.Token).ToUnit())).Bracket(), FileWriteMode.CreateNew)
           select copied;

    // --- [CONTENT]

    public static RenderCheck TexturesFound { get; } = new(static plan =>
        from worn in IO.lift(() => Missing(plan.Document, Surfaces(plan.Document))).OnMainThread
        from shown in Each(static (plan, job, index) => job.Materials.MapM(row => row.Made(plan.Document))
            .Map(made => Missing(plan.Document, Assets(made.Map<RenderContent>(identity)), Some(index))).Bracket().OnMainThread).Find(plan)
        select worn + shown);

    public static RenderCheck SurroundingsFound { get; } = Framed(static (plan, _, index, _, settings) =>
        use(() => settings.GroundPlane).Bind(ground => IO.lift(() =>
            (RenderEnvironments.ForRendering(plan.Document, settings).Choose(static row => row.Environment.Map<RenderContent>(identity))
                + Conversions.Present(ground.Enabled, ground.MaterialInstanceId).Bind(id => Optional<RenderContent>(plan.Document.RenderMaterials.Find(id))).ToSeq()).Strict()))
            .Map(contents => Missing(plan.Document, Assets(contents), Some(index))));

    public static RenderCheck FontsFound { get; } = new(static plan => Annotations.MissingFonts(plan.Document).Map(static fonts =>
        fonts.RhinoCount.Filter(static count => count > 0u).Map(static count => Found(RhinoReason.Missing, count)).ToSeq()
        + fonts.CandidateNames.Map(static name => Found(RhinoReason.Missing, name))));

    // --- [LIGHT]

    [Description("Lights a person switched off, each with a way to switch it on")]
    public static RenderCheck LightsOn { get; } = new(static plan => IO.lift(() => Conversions.Rows(plan.Document.Lights)
        .Filter(static row => !row.IsDeleted && !row.LightGeometry.IsEnabled).Map(row => {
            string name = Conversions.Present(row.Name).IfNone(static () => LocalText.Of("A light").Local);
            string caption = LocalText.Of("Switch it on").Local;
            return new RenderFinding(Error.New(LocalText.Of("{0} is switched off", name).Local, Fault.Of(RhinoReason.Unavailable, row.Id))) {
                Owner = Conversions.Present(row.Name),
                Objects = [row.Id],
                Remedy = (caption, Commits.Commit(plan.Document, caption, Lights.Edit(plan.Document, row.Id, Step.Set(static (Light light) => light.IsEnabled, value: true)).Map(unit))),
            };
        }).Strict()).OnMainThread);

    public static RenderCheck ViewsMatch { get; } = new(static plan =>
        (from model in PictureLighting.Of(plan.Document)
         from views in model.Shown(plan.Document, plan.Views)
         from renders in Inspected(plan, (job, index, _, settings) => model.Rendered(plan.Document, settings, job.Renderer)
             .Map(light => Seq((Job: job, Index: index, Light: light))))
         select Unlike(plan.Document, model, views, renders)) | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Seq<RenderFinding>())));

    // --- [RESOURCES]

    public static RenderCheck GpuAvailable { get; } = Renderers(static (id, _) => CyclesSettings.PlugInId.Map(cycles => Conversions.Present(
        RhinoApp.IsSafeModeEnabled && id == cycles, Found(RhinoReason.Unavailable, (id, nameof(RhinoApp.IsSafeModeEnabled))))));

    public static RenderCheck Memory { get; } = Framed(static (plan, job, index, size, settings) =>
        from window in IO.lift(job.Largest(size))
        from request in ChannelRequest.Read(settings)
        let available = GC.GetGCMemoryInfo().TotalAvailableMemoryBytes
        let bytes = long.CreateSaturating((Int128)window.Width * window.Height * request.PixelBytes)
        select Conversions.Present(!double.IsFinite(plan.MemoryShare) || bytes > plan.MemoryShare * available,
            Found(RhinoReason.OutOfMemory, (bytes, available, plan.MemoryShare), index)).ToSeq());

    public static RenderCheck AutoSaveOff { get; } = new(static _ => IO.lift(static () => Conversions.Present(
        SupportOptions.AutoSaveRenderings(),
        Found(RhinoReason.Repeated, nameof(SupportOptions.AutoSaveRenderings)) with {
            Remedy = (LocalText.Of("Stop Rhino saving renderings").Local, IO.lift(static () => SupportOptions.SetAutoSaveRenderings(b: false))),
        }).ToSeq()));

    // --- [ROWS]

    public static Seq<RenderCheck> Standard { get; } = [
        RendererInstalled, ViewExists, OverscanPossible, SizeValid, OutputWritable, RhinoIdle, Space,
        LinksReadable, LinksCurrent, TexturesFound, SurroundingsFound, FontsFound, LightsOn, ViewsMatch, GpuAvailable, Memory, AutoSaveOff,
    ];

    // --- [FINDINGS]

    private static Seq<RenderFinding> Unlike(RhinoDoc doc, PictureLighting model, Seq<PictureLighting> views, Seq<(RenderJob Job, int Index, PictureLighting Light)> renders) {
        Seq<PictureLighting> lit = renders.IsEmpty ? [model] : renders.Map(static render => render.Light).Strict();
        Seq<LightingDifference> own = model.Differences(lit);
        return own.Map(difference => Told(difference, Conversions.Present(doc.Name), difference.Renders.Choose(at => renders.At(at)).Strict() switch {
            [var first, ..] and var differing when differing.ForAll(render => difference.Aspect.Compare("", first.Light, render.Light).IsNone)
                => difference.Aspect.Copy.Map(copy => Lit(doc, first.Job, copy)),
            _ => None,
        })).Strict() + views.Bind(view => view.Differences(lit)
            .Filter(difference => !own.Exists(told => told.Aspect == difference.Aspect) || difference.Aspect.Compare("", view, model).IsSome)
            .Map(difference => Told(difference, view.View.Map(static held => held.Mode.Name), view.Matching(doc, difference.Aspect, model)))).Strict();

        RenderFinding Told(LightingDifference difference, Option<string> owner, Option<(string Caption, IO<Unit> Run)> remedy)
            => new(Error.New(difference.Statement, Fault.Of(RhinoReason.Mismatched, difference))) {
                Owner = owner,
                Remedy = remedy,
                Jobs = difference.Renders.Choose(at => renders.At(at)).Map(static render => render.Index).Strict(),
            };
    }

    private static (string Caption, IO<Unit> Run) Lit(RhinoDoc doc, RenderJob job, Func<RenderSettings, RenderSettings, IO<Unit>> copy) {
        string caption = LocalText.Of("Light the model as this render").Local;
        return (caption, Commits.Commit(doc, caption, job.Inspect(doc, (_, settings) =>
            RenderSettingsSource.Edit(doc, Step.Write<RenderSettings>(held => copy(settings, held))))));
    }

    private static RenderFinding Linked(RhinoDoc doc, LinkClosure links, DefinitionGraph graph, DefinitionLink link, RenderFinding finding) {
        static Seq<T> Reach<T>(Seq<T> roots, Func<T, Seq<T>> parents) where T : notnull
            => toSeq(SuperEnumerable.Generate((Seen: HashSet<T>(), Pending: roots), state => {
                HashSet<T> seen = state.Seen.AddRange(state.Pending);
                return (Seen: seen, Pending: state.Pending.Bind(parents).Filter(item => !seen.Contains(item)).Distinct().Strict());
            }).TakeWhile(static state => !state.Pending.IsEmpty).SelectMany(static state => state.Pending)).Strict();

        Seq<Guid> definitions = Reach(Seq(link), edge => edge.Source == links.Root ? [] : toSeq(links.Graph.InEdges(edge.Source)))
            .Filter(edge => edge.Source == links.Root).Map(static edge => edge.Definition).Distinct().Strict();
        Seq<Guid> placed = Reach(definitions.Filter(graph.Nesting.ContainsVertex), id => toSeq(graph.Nesting.OutEdges(id)).Map(static edge => edge.Target));
        return finding with {
            Objects = placed.Bind(id => graph.Placements.Find(id).IfNone([])).Distinct().Strict(),
            Asset = Stored(link.Target),
            Owner = Conversions.Present(link.Name),
            Remedy = link.Outdated ? (LocalText.Of("Update linked block").Local, Reload()) : (LocalText.Of("Locate linked block").Local, Relink()),
        };

        IO<InstanceDefinition> Definition(Guid id) => use(IO.lift(() => Conversions.Required(doc.InstanceDefinitions.Find(id, ignoreDeletedInstanceDefinitions: true), subject: id)));

        IO<Unit> Reload()
            => definitions.IterM(id => Definition(id).Bind(row => Calls.Accepted(() => doc.InstanceDefinitions.RefreshLinkedBlock(row)))).Bracket().OnMainThread;

        IO<Unit> Relink()
            => link.Source != links.Root
                ? Located(doc, LocalText.Of("Linked block folder")) >> Reload()
                : (from row in Definition(link.Definition)
                   from path in StockDialog.File(LocalText.Of("Locate {0}", link.Name), new FileRules(FileChoice.Open), doc)
                   from changed in Definitions.Reconcile(doc, [new PlannedDefinition.FromFile(DefinitionMetadata.Of(row), path) {
                       Update = row.UpdateType,
                       Layers = row.LayerStyle,
                       SkipNested = row.SkipNestedLinkedDefinitions,
                       Relative = row.HasRelativePath,
                   }])
                   select unit).Bracket().OnMainThread;
    }

    private static Seq<(string Path, Option<Guid> Texture, Seq<Guid> Objects, Option<string> Owner)> Surfaces(RhinoDoc doc) {
        Func<RenderContent, Seq<(string Path, Option<Guid> Texture)>> files = memo<RenderContent, Seq<(string, Option<Guid>)>>(
            static content => Files(content).Distinct().Strict());

        Seq<(string Path, Option<Guid> Texture)> Assets(RhinoObject item)
            => Contents.Materials(item).Bind(files)
                + Seq(Optional(item.GetMaterial(frontMaterial: true)), Optional(item.GetMaterial(frontMaterial: false))).Somes().Distinct().Bind(static paint =>
                    Conversions.Rows(paint.GetTextures()).Choose(static texture => {
                        using (texture)
                            return Conversions.Present(texture.FileName).Map(static path => (Path: path, Texture: Option<Guid>.None));
                    }).Strict());

        return SceneMember.Of(SceneMember.Placed(doc)).Bind(row => Assets(row.Item).Map(asset => (asset.Path, asset.Texture, row.Objects, Owner: row.Name)));
    }

    private static Seq<RenderFinding> Missing(
        RhinoDoc doc, Seq<(string Path, Option<Guid> Texture, Seq<Guid> Objects, Option<string> Owner)> assets, Option<int> job = default)
        => toSeq(assets.GroupBy(static row => Utilities.ExpandEnvVarsInFileName(row.Path), StringComparer.OrdinalIgnoreCase))
            .Filter(rows => Conversions.Present(Utilities.FindFile(doc, rows.Key)).IsNone)
            .Map(rows => {
                Seq<Guid> targets = toSeq(rows).Choose(static row => row.Texture).Distinct().Strict();
                return Found(RhinoReason.Missing, rows.Key, job) with {
                    Asset = Some(rows.Key),
                    Owner = toSeq(rows).Choose(static row => row.Owner).Head,
                    Objects = toSeq(rows).Bind(static row => row.Objects).Distinct().Strict(),
                    Remedy = (LocalText.Of("Locate and relink textures").Local, Relink(doc, rows.Key, targets)),
                };
            }).Strict();

    private static Seq<(string Path, Option<Guid> Texture, Seq<Guid> Objects, Option<string> Owner)> Assets(Seq<RenderContent> contents)
        => contents.Distinct().Bind(static content => Files(content).Map(asset => (asset.Path, asset.Texture, Objects: Seq<Guid>(), Owner: Conversions.Present(content.Name)))).Strict();

    private static Seq<(string Path, Option<Guid> Texture)> Files(RenderContent content)
        => Contents.Tree(content).Bind(item =>
            Conversions.Rows(item.FilesToEmbed).Choose(static path => Conversions.Present(path)).Map(static path => (Path: path, Texture: Option<Guid>.None))
            + Optional(item as RenderTexture).Bind(static texture => Conversions.Present(texture.Filename).Map(path => (Path: path, Texture: Some(texture.Id)))).ToSeq());

    private static IO<Unit> Located(RhinoDoc doc, string title)
        => StockDialog.Folder(title, doc)
            .Bind(folder => IO.lift(() => Fault.Unless(
                FileSettings.GetSearchPaths().Contains(folder.To(), StringComparer.OrdinalIgnoreCase) || FileSettings.AddSearchPath(folder.To(), -1) >= 0,
                RhinoReason.Declined, folder)))
            .OnMainThread;

    private static IO<Unit> Relink(RhinoDoc doc, string path, Seq<Guid> targets)
        => (from materials in IO.lift(() => Conversions.Rows(doc.Materials)
                .Filter(static paint => !paint.IsDeleted && !paint.IsReference && paint.RenderMaterialInstanceId == Guid.Empty).Strict())
            from rows in materials.MapM(paint => Scopes.Acquired(Calls.Many(paint.GetTextures, minimum: 0))
                .Map(textures => (Original: paint, Missing: textures.Filter(texture =>
                    string.Equals(Utilities.ExpandEnvVarsInFileName(texture.FileName), path, StringComparison.OrdinalIgnoreCase)).Strict())))
            let legacy = rows.Filter(static row => !row.Missing.IsEmpty).Strict()
            let filename = Path.GetFileName(path.Replace('\\', '/'))
            from resolved in targets.IsEmpty && legacy.IsEmpty
                ? Located(doc, LocalText.Of("Texture folder")) >> IO.lift(() => Conversions.Present(Utilities.FindFile(doc, filename)).ToFin(Fault.Of(RhinoReason.Missing, path)))
                : StockDialog.File(LocalText.Of("Locate {0}", filename), new FileRules(FileChoice.Open), doc).Map(static file => file.To())
            from changed in targets.IterM(id => Calls.Of(() => RenderContent.FromId(doc, id)).Bind(texture =>
                Contents.Edit(texture, Step.Write<RenderContent>(content => IO.lift(() => ignore(content.Filename = resolved))))).Map(unit))
            from written in unless(legacy.IsEmpty,
                from reference in Scopes.Acquired(Calls.Of(() => FileReference.CreateFromFullPath(resolved)))
                from applied in legacy.IterM(row => Relinked(doc, reference, row))
                select unit).As()
            select unit).Bracket().OnMainThread;

    private static IO<Unit> Relinked(RhinoDoc doc, FileReference reference, (Material Original, Seq<Texture> Missing) row)
        => (from staged in use(() => new Material(row.Original))
            from edited in row.Missing.IterM(texture => IO.lift(() => ignore(texture.FileReference = reference))
                >> Calls.Accepted(() => staged.SetTexture(texture, texture.TextureType)))
            from stored in Calls.Accepted(() => doc.Materials.Modify(staged, row.Original.Index, quiet: true))
            select unit).Bracket();

    private static RenderFinding Found(RhinoReason reason, object subject, Option<int> job = default, Option<Error> inner = default)
        => new(Fault.Of(reason, subject, job, inner)) { Jobs = job.ToSeq() };

    private static RenderFinding Refused(RhinoReason reason, object subject, Option<int> job = default, Option<Error> inner = default)
        => Found(reason, subject, job, inner) with { Refuses = true };

    private static bool Reported(Error error)
        => !error.Is(Errors.Cancelled) && !error.IsCancellation && !error.Only(RhinoReason.Exited) && !error.HasException<OutOfMemoryException>();

    private static IO<Seq<RenderFinding>> Kept(IO<Seq<RenderFinding>> found, int job)
        => found | @catch(Reported, error => IO.pure(Seq(new RenderFinding(error, Refuses: true) { Jobs = [job] })));

    private static RenderCheck Each(Func<RenderPlan, RenderJob, int, IO<Seq<RenderFinding>>> find)
        => new(plan => plan.Jobs.Map(static (job, index) => (Job: job, Index: index)).MapM(row => Kept(find(plan, row.Job, row.Index), row.Index)).Map(static found => found.Flatten()));

    private static RenderCheck Renderers(Func<Guid, Seq<RenderJob>, IO<Option<RenderFinding>>> find)
        => new(plan =>
            from known in plan.Jobs.Map(static (job, index) => (Job: job, Index: index)).MapM(static row => row.Job.Renderer.Id.Map(id => (Id: id, row.Job, row.Index)))
            from found in toSeq(known.GroupBy(static row => row.Id)).MapM(rows => find(rows.Key, toSeq(rows).Map(static row => row.Job).Strict())
                .Map(finding => finding.Map(held => held with { Jobs = toSeq(rows).Map(static row => row.Index).Strict() })))
            select found.Somes().Strict());

    private static RenderCheck Framed(Func<RenderPlan, RenderJob, int, Size, RenderSettings, IO<Seq<RenderFinding>>> find)
        => new(plan => Inspected(plan, (job, index, size, settings) => Kept(find(plan, job, index, size, settings), index)));

    private static IO<Seq<T>> Inspected<T>(RenderPlan plan, Func<RenderJob, int, Size, RenderSettings, IO<Seq<T>>> read)
        => plan.Jobs.Map(static (job, index) => (Job: job, Index: index)).MapM(row => row.Job.Inspect(plan.Document, (size, settings) => read(row.Job, row.Index, size, settings))
            | @catch(Reported, static _ => IO.pure(Seq<T>())))
            .Map(static found => found.Flatten());

    private static RenderCheck Outputs(Func<RenderPlan, Seq<(FileOutput Output, Fin<FolderPath> Folder, Option<DirectoryInfo> Nearest)>, Seq<RenderFinding>> find)
        => new(plan => IO.lift(() => find(plan, plan.Outputs
            .Map(output => (Output: output, Folder: output.Folder.Of(Conversions.Present(plan.Document.Path).Bind(static path => FilePath.From(path).ToOption()))))
            .Map(static row => (row.Output, row.Folder, Nearest: row.Folder.ToOption().Bind(static folder =>
                toSeq(LanguageExt.List.unfold(Some(new DirectoryInfo(folder.To())), static current => current.Map(static held => (held, Optional(held.Parent)))))
                    .Find(static parent => parent.Exists))))
            .Strict())));

    private static RenderCheck Linked(Func<RenderPlan, LinkClosure, DefinitionGraph, Seq<RenderFinding>> find)
        => new(plan =>
            from links in plan.Linked
            from graph in plan.Definitions
            select find(plan, links, graph));

    private static Option<string> Stored(LinkedModel model)
        => model switch {
            LinkedModel.Opened or LinkedModel.Missing => None,
            LinkedModel.Stored { Path: var path } => Some(path.To()),
        };
}
