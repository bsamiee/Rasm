using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.Traversals;
using Rasm.Skia.Editing.Properties;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.PlugIns;
using Rhino.Render;
using SuperLinq;

namespace Rasm.RhinoCommon.Render.Sessions;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CheckGrade { Refusal, Caution }

public sealed record RenderPlan(RhinoDoc Document, Seq<RenderJob> Jobs, Seq<FileOutput> Outputs) {
    private Func<RhinoDoc, IO<LinkClosure>> ReadLinks { get; init; } = OpenLinks;
    private Func<RhinoDoc, IO<DefinitionGraph>> ReadDefinitions { get; init; } = DefinitionGraph.Read;

    public IO<LinkClosure> Linked => ReadLinks(Document);
    public IO<DefinitionGraph> Definitions => ReadDefinitions(Document);

    internal RenderPlan Preflight() => this with { ReadLinks = Shared(OpenLinks), ReadDefinitions = Shared(DefinitionGraph.Read) };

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

public sealed record Remedy(string Caption, IO<Unit> Run);

public sealed record RenderFinding(CheckGrade Grade, Error Reason) {
    public Option<string> Asset { get; init; }
    public Option<string> Owner { get; init; }
    public Option<Remedy> Remedy { get; init; }
    public Option<int> Job { get; init; }
    public Seq<Guid> Objects { get; init; }
}

public sealed record RenderFindings(Seq<RenderFinding> Found) {
    public Fin<Unit> Accepted
        => Found.Filter(static found => found.Grade is CheckGrade.Refusal).Map(static found => found.Reason) switch {
            { IsEmpty: true } => unit,
            var refusals => Error.Many(refusals),
        };

    public static IO<RenderFindings> Of(RenderPlan plan, Option<Seq<RenderCheck>> checks = default)
        => IO.lift(plan.Preflight).Bind(scope => checks.IfNone(static () => RenderCheck.Standard()).MapM(check => check.Find(scope)))
            .Map(static found => new RenderFindings(found.Flatten()));
}

public sealed record RenderCheck(Func<RenderPlan, IO<Seq<RenderFinding>>> Find) {
    public static Seq<RenderCheck> Standard(long reserve = StandardCheck.DefaultReserve, double share = StandardCheck.DefaultShare, params Seq<StandardCheck> without)
        => toSeq(StandardCheck.Items).Filter(kind => !without.Exists(held => held == kind)).Map(kind => kind.Check(reserve, share));
}

[SmartEnum]
public sealed partial class StandardCheck {
    internal const long DefaultReserve = 256L << 20;
    internal const double DefaultShare = 0.8d;

    private StandardCheck(RenderCheck check) : this((_, _, _) => check) { }

    [UseDelegateFromConstructor]
    public partial RenderCheck Check(long reserve = DefaultReserve, double share = DefaultShare, long required = 0L);

    // --- [JOBS]

    public static readonly StandardCheck RendererInstalled = new(Each(static (_, job, index) => job.Renderer.Id.Map(id => Conversions.Present(
        !PlugIn.PlugInExists(id, out bool _, out bool _),
        Found(CheckGrade.Refusal, RhinoReason.Missing, id, index) with {
            Remedy = job.Renderer switch {
                Renderer.Current => Some(new Remedy(LocalText.Of("Render with Rhino Render").Local, CyclesSettings.PlugInId.Bind(static plugIn => Renderer.Chosen.Write(plugIn)))),
                Renderer.Installed or Renderer.Own => Option<Remedy>.None,
            },
        }).ToSeq())));

    public static readonly StandardCheck ViewExists = new(Each(static (doc, job, index) => job.View.Match(
        Some: view => view.Exists(doc).Map(exists => Conversions.Present(!exists, Found(CheckGrade.Refusal, RhinoReason.Missing, view, index)).ToSeq()),
        None: static () => IO.pure(Seq<RenderFinding>()))));

    public static readonly StandardCheck OverscanPossible = new(Each(static (_, job, index) => IO.pure(Conversions.Present(
        job.Overscan > 0d && job.View.Exists(static view => view is RenderView.Snapshot),
        Found(CheckGrade.Refusal, RhinoReason.Unsupported, (job.View, job.Overscan), index)).ToSeq())));

    public static readonly StandardCheck SizeValid = new(Each(static (doc, job, index) => job.Extent(doc)
        .Map(size => Conversions.Present(size is not { Width: > 0, Height: > 0 }, Found(CheckGrade.Refusal, RhinoReason.OutOfRange, size, index)).ToSeq())
        | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), error => IO.pure(Seq(Found(CheckGrade.Refusal, RhinoReason.OutOfRange, job.Start, index, error))))));

    // --- [OUTPUTS]

    public static readonly StandardCheck OutputWritable = new(Outputs(static rows => rows.Bind(static row => row.Folder.Match(
        Succ: folder => row.Nearest.Exists(static existing => !existing.Attributes.HasFlag(FileAttributes.ReadOnly)) switch {
            true => Seq<RenderFinding>(),
            false => Seq(Found(CheckGrade.Refusal, RhinoReason.Unwritable, folder)),
        },
        Fail: error => Seq(Found(CheckGrade.Refusal, RhinoReason.Unwritable, row.Output.Folder, None, error))))));

    public static readonly StandardCheck RhinoIdle = new(Each(static (_, job, index) => RenderSession.Latest(job.Renderer)
        .Bind(static found => found.Traverse(static session => session.State).As())
        .Map(state => state
            .Filter(static held => held.Status is RenderStatus.Initializing or RenderStatus.Rendering or RenderStatus.Paused or RenderStatus.Waiting)
            .Map(held => Found(CheckGrade.Refusal, RhinoReason.Taken, (job.Renderer, held.Status), index))
            .ToSeq())));

    public static readonly StandardCheck Space = new(static (reserve, _, required) =>
        Outputs(rows => rows.Choose(row =>
            from folder in row.Folder.ToOption()
            from existing in row.Nearest
            from free in Try.lift(() => new DriveInfo(existing.FullName).AvailableFreeSpace).Run().ToOption()
            let total = long.CreateSaturating((Int128)reserve + required)
            where reserve < 0 || required < 0 || (Int128)free < (Int128)reserve + required
            select Found(CheckGrade.Refusal, RhinoReason.Unwritable, (folder, free, required: total)))));

    // --- [LINKS]

    public static readonly StandardCheck LinksReadable = new(Linked(static (doc, links, graph) =>
        links.Broken.Map(broken => Linked(doc, links, graph, broken.Link,
            Found(CheckGrade.Refusal, RhinoReason.Unreadable, (broken.Link.Name, Stored(broken.Link.Target)), None, broken.Error)))
        + links.Graph.Components.Cyclic.Map(cycle => {
            RenderFinding failure = Found(CheckGrade.Refusal, RhinoReason.Unreadable, cycle.Choose(Stored));
            return cycle.Head.Bind(model => toSeq(links.Graph.InEdges(model)).Find(edge => cycle.Exists(source => source == edge.Source)))
                .Map(edge => Linked(doc, links, graph, edge, failure)).IfNone(failure);
        })));

    public static readonly StandardCheck LinksCurrent = new(Linked(static (doc, links, graph) =>
        links.Stale.Map(stale => Linked(doc, links, graph, stale, Found(CheckGrade.Caution, RhinoReason.Mismatched, (stale.Name, Stored(stale.Target)))))
        + links.Mismatched.Map(row => Linked(doc, links, graph, row.Link,
            Found(CheckGrade.Caution, RhinoReason.Mismatched, (row.Link.Name, row.Link.UnitSystem, Stored(row.Link.Target), row.FileUnit))))
        + Conversions.Present(
            links.Graph.EdgeCount > 0 && doc.LinkedInstanceDefinitionUpdate is LinkedInstanceDefinitionUpdateStyle.Prompt,
            Found(CheckGrade.Caution, RhinoReason.Declined, LinkedInstanceDefinitionUpdateStyle.Prompt) with {
                Remedy = Some(new Remedy(LocalText.Of("Update linked blocks without asking").Local,
                    IO.lift(() => ignore(doc.LinkedInstanceDefinitionUpdate = LinkedInstanceDefinitionUpdateStyle.AlwaysUpdate)))),
            }).ToSeq()));

    // --- [CONTENT]

    public static readonly StandardCheck TexturesFound = new(new RenderCheck(static plan =>
        IO.lift(() => Missing(plan.Document, Surfaces(plan.Document))).OnMainThread));

    public static readonly StandardCheck SurroundingsFound = new(Each(static (doc, job, index) =>
        job.Inspect(doc, (_, settings) => Surroundings(doc, settings).Map(assets => Missing(doc, assets, Some(index))))
            | @catch(static error => error.Only(RhinoReason.Invalid, RhinoReason.OutOfRange, RhinoReason.Missing, RhinoReason.Unsupported), static _ => IO.pure(Seq<RenderFinding>()))));

    public static readonly StandardCheck FontsFound = new(new RenderCheck(static plan => Fonts.Missing(plan.Document).Map(static fonts =>
        fonts.RhinoCount.Filter(static count => count > 0u).Map(static count => Found(CheckGrade.Caution, RhinoReason.Missing, count)).ToSeq()
        + fonts.CandidateNames.Map(static name => Found(CheckGrade.Caution, RhinoReason.Missing, name)))));

    // --- [RESOURCES]

    public static readonly StandardCheck GpuAvailable = new(Each(static (_, job, index) =>
        from id in job.Renderer.Id
        from cycles in CyclesSettings.PlugInId
        let safe = RhinoApp.IsSafeModeEnabled
        select Conversions.Present(safe && id == cycles, Found(CheckGrade.Caution, RhinoReason.Unavailable, (id, nameof(RhinoApp.IsSafeModeEnabled)), index)).ToSeq()));

    public static readonly StandardCheck Memory = new(static (_, share, _) =>
        Each((doc, job, index) => job.Inspect(doc, (size, settings) => ChannelRequest.Read(settings).Map(request => {
            long available = GC.GetGCMemoryInfo().TotalAvailableMemoryBytes;
            long bytes = long.CreateSaturating((Int128)size.Width * size.Height * request.PixelBytes);
            return Conversions.Present(!double.IsFinite(share) || bytes > share * available,
                Found(CheckGrade.Caution, RhinoReason.OutOfMemory, (bytes, available, share), index)).ToSeq();
        })) | @catch(static error => error.Only(RhinoReason.Invalid, RhinoReason.OutOfRange, RhinoReason.Missing, RhinoReason.Unsupported), static _ => IO.pure(Seq<RenderFinding>()))));

    public static readonly StandardCheck AutoSaveOff = new(new RenderCheck(static _ => IO.lift(static () => Conversions.Present(
        SupportOptions.AutoSaveRenderings(),
        Found(CheckGrade.Caution, RhinoReason.Repeated, nameof(SupportOptions.AutoSaveRenderings)) with {
            Remedy = Some(new Remedy(LocalText.Of("Stop Rhino saving renderings").Local, IO.lift(static () => SupportOptions.SetAutoSaveRenderings(b: false)))),
        }).ToSeq())));

    // --- [FINDINGS]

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
            Remedy = Some(link.Outdated
                ? new Remedy(LocalText.Of("Update linked block").Local, Reload())
                : new Remedy(LocalText.Of("Locate linked block").Local, Relink())),
        };

        IO<InstanceDefinition> Definition(Guid id) => use(IO.lift(() => Conversions.Required(doc.InstanceDefinitions.Find(id, ignoreDeletedInstanceDefinitions: true), subject: id)));

        IO<Unit> Reload()
            => definitions.IterM(id => Definition(id).Bind(row => Calls.Accepted(() => doc.InstanceDefinitions.RefreshLinkedBlock(row)))).Bracket().OnMainThread;

        IO<Unit> Relink()
            => link.Source != links.Root
                ? Located(doc, LocalText.Of("Linked block folder")) >> Reload()
                : (from row in Definition(link.Definition)
                   from path in new ValueDialog<FilePath>(LocalText.Of("Locate {0}", link.Name), ValueKind.File(new FileRules(FileChoice.Open))).Ask(Some(doc))
                   from changed in Plans.Reconcile(doc, [new PlannedDefinition.FromFile(DefinitionMetadata.Of(row), path) {
                       Update = row.UpdateType,
                       Layers = row.LayerStyle,
                       SkipNested = row.SkipNestedLinkedDefinitions,
                       Paths = Conversions.Present(row.SourceArchiveRelativePath).IsSome ? PathStyle.Relative : PathStyle.Absolute,
                   }])
                   select unit).Bracket().OnMainThread;
    }

    private static Seq<(string Path, Option<Guid> Texture, Seq<Guid> Objects, Option<string> Owner)> Surfaces(RhinoDoc doc) {
        Func<RenderContent, Seq<(string Path, Option<Guid> Texture)>> files = memo<RenderContent, Seq<(string, Option<Guid>)>>(
            static content => Files(content).Distinct().Strict());

        Seq<(string Path, Option<Guid> Texture)> Assets(RhinoObject item)
            => FrameLayers.Materials(item).Bind(paint => files(paint))
                + Seq(Optional(item.GetMaterial(frontMaterial: true)), Optional(item.GetMaterial(frontMaterial: false))).Somes().Distinct().Bind(static paint =>
                    Conversions.Rows(paint.GetTextures()).Choose(static texture => {
                        using (texture)
                            return Conversions.Present(texture.FileName).Map(static path => (Path: path, Texture: Option<Guid>.None));
                    }).Strict());

        return FrameLayers.Members(FrameLayers.Objects(doc)).Bind(row => Assets(row.Item).Map(asset => (asset.Path, asset.Texture, row.Objects, Owner: row.Name)));
    }

    private static IO<Seq<(string Path, Option<Guid> Texture, Seq<Guid> Objects, Option<string> Owner)>> Surroundings(RhinoDoc doc, RenderSettings settings)
        => use(() => settings.GroundPlane).Bind(ground => IO.lift(() =>
            (RenderEnvironments.ForRendering(doc, settings).Choose(static row => row.Environment.Map<RenderContent>(identity))
                + Conversions.Present(ground.Enabled, ground.MaterialInstanceId).Bind(id => Optional<RenderContent>(doc.RenderMaterials.Find(id))).ToSeq())
            .Distinct().Bind(static content => Files(content).Map(asset => (asset.Path, asset.Texture, Objects: Seq<Guid>(), Owner: Conversions.Present(content.Name)))).Strict()));

    private static Seq<RenderFinding> Missing(
        RhinoDoc doc, Seq<(string Path, Option<Guid> Texture, Seq<Guid> Objects, Option<string> Owner)> assets, Option<int> job = default)
        => toSeq(assets.GroupBy(static row => Utilities.ExpandEnvVarsInFileName(row.Path), StringComparer.OrdinalIgnoreCase))
            .Filter(rows => Conversions.Present(Utilities.FindFile(doc, rows.Key)).IsNone)
            .Map(rows => {
                Seq<Guid> targets = toSeq(rows).Choose(static row => row.Texture).Distinct().Strict();
                return Found(CheckGrade.Caution, RhinoReason.Missing, rows.Key, job) with {
                    Asset = Some(rows.Key),
                    Owner = toSeq(rows).Choose(static row => row.Owner).Head,
                    Objects = toSeq(rows).Bind(static row => row.Objects).Distinct().Strict(),
                    Remedy = Some(new Remedy(LocalText.Of("Locate and relink textures").Local, Relink(doc, rows.Key, targets))),
                };
            }).Strict();

    private static Seq<(string Path, Option<Guid> Texture)> Files(RenderContent content)
        => Contents.Tree(content).Bind(item =>
            Conversions.Rows(item.FilesToEmbed).Choose(static path => Conversions.Present(path)).Map(static path => (Path: path, Texture: Option<Guid>.None))
            + Optional(item as RenderTexture).Bind(static texture => Conversions.Present(texture.Filename).Map(path => (Path: path, Texture: Some(texture.Id)))).ToSeq());

    private static IO<Unit> Located(RhinoDoc doc, Rhino.UI.LocalizeStringPair title)
        => new ValueDialog<FilePath>(title, ValueKind.File(new FileRules(FileChoice.Folder))).Ask(Some(doc))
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
                : new ValueDialog<FilePath>(LocalText.Of("Locate {0}", filename), ValueKind.File(new FileRules(FileChoice.Open))).Ask(Some(doc)).Map(static file => file.To())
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

    private static RenderFinding Found(CheckGrade grade, RhinoReason reason, object subject, Option<int> job = default, Option<Error> inner = default)
        => new(grade, Fault.Of(reason, subject, job, inner)) { Job = job };

    private static RenderCheck Each(Func<RhinoDoc, RenderJob, int, IO<Seq<RenderFinding>>> find)
        => new(plan => plan.Jobs.Map((job, index) => (Job: job, Index: index)).MapM(row => find(plan.Document, row.Job, row.Index)).Map(static found => found.Flatten()));

    private static RenderCheck Outputs(Func<Seq<(FileOutput Output, Fin<FolderPath> Folder, Option<DirectoryInfo> Nearest)>, Seq<RenderFinding>> find)
        => new(plan => IO.lift(() => find(plan.Outputs
            .Map(output => (Output: output, Folder: output.Folder.Of(Conversions.Present(plan.Document.Path).Bind(static path => FilePath.From(path).ToOption()))))
            .Map(static row => (row.Output, row.Folder, Nearest: row.Folder.ToOption().Bind(static folder =>
                toSeq(LanguageExt.List.unfold(Some(new DirectoryInfo(folder.To())), static current => current.Map(static held => (held, Optional(held.Parent)))))
                    .Find(static parent => parent.Exists))))
            .Strict())));

    private static RenderCheck Linked(Func<RhinoDoc, LinkClosure, DefinitionGraph, Seq<RenderFinding>> find)
        => new(plan =>
            from links in plan.Linked
            from graph in plan.Definitions
            select find(plan.Document, links, graph));

    private static Option<string> Stored(LinkedModel model)
        => model switch {
            LinkedModel.Opened or LinkedModel.Missing => None,
            LinkedModel.Stored { Path: var path } => Some(path.To()),
        };
}
