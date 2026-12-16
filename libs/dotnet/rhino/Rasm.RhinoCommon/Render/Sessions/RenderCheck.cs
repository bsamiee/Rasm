using Rasm.Data.Files;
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
using Rasm.UI.Editing.Properties;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.PlugIns;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Sessions;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CheckGrade { Refusal, Caution }

[SmartEnum]
public sealed partial class StandardCheck {
    public static readonly StandardCheck RendererInstalled = new(static (_, _) => RenderCheck.RendererInstalled);
    public static readonly StandardCheck ViewExists = new(static (_, _) => RenderCheck.ViewExists);
    public static readonly StandardCheck OverscanPossible = new(static (_, _) => RenderCheck.OverscanPossible);
    public static readonly StandardCheck SizeValid = new(static (_, _) => RenderCheck.SizeValid);
    public static readonly StandardCheck OutputWritable = new(static (_, _) => RenderCheck.OutputWritable);
    public static readonly StandardCheck RhinoIdle = new(static (_, _) => RenderCheck.RhinoIdle);
    public static readonly StandardCheck Space = new(static (reserve, _) => RenderCheck.Space(reserve));
    public static readonly StandardCheck LinksReadable = new(static (_, _) => RenderCheck.LinksReadable);
    public static readonly StandardCheck LinksCurrent = new(static (_, _) => RenderCheck.LinksCurrent);
    public static readonly StandardCheck TexturesFound = new(static (_, _) => RenderCheck.TexturesFound);
    public static readonly StandardCheck FontsFound = new(static (_, _) => RenderCheck.FontsFound);
    public static readonly StandardCheck GpuAvailable = new(static (_, _) => RenderCheck.GpuAvailable);
    public static readonly StandardCheck Memory = new(static (_, share) => RenderCheck.Memory(share));
    public static readonly StandardCheck AutoSaveOff = new(static (_, _) => RenderCheck.AutoSaveOff);

    [UseDelegateFromConstructor]
    public partial RenderCheck Check(long reserve, double share);
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RenderPlan(RhinoDoc Document, Seq<RenderJob> Jobs, Seq<FileOutput> Outputs);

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
        => checks.IfNone(static () => RenderCheck.Standard()).MapM(check => check.Find(plan)).Map(static found => new RenderFindings(found.Flatten()));
}

public sealed record RenderCheck(Func<RenderPlan, IO<Seq<RenderFinding>>> Find) {

    // --- [RENDERERS]

    public static RenderCheck RendererInstalled { get; } = Each(static (_, job, index) => job.Renderer.Id.Map(id => Conversions.Present(
        !PlugIn.PlugInExists(id, out bool _, out bool _),
        Found(CheckGrade.Refusal, RhinoReason.Missing, id, index) with {
            Remedy = job.Renderer switch {
                Renderer.Current => Some(new Remedy(LocalText.Of("Render with Rhino Render").Local, CyclesSettings.PlugInId.Bind(static plugIn => Renderer.Chosen.Write(plugIn)))),
                Renderer.Installed or Renderer.Own => Option<Remedy>.None,
            },
        }).ToSeq()));

    public static RenderCheck RhinoIdle { get; } = Each(static (_, job, index) => RenderSession.Latest(job.Renderer)
        .Bind(static found => found.Traverse(static session => session.State).As())
        .Map(state => state
            .Filter(static held => held.Status is RenderStatus.Initializing or RenderStatus.Rendering or RenderStatus.Paused or RenderStatus.Waiting)
            .Map(held => Found(CheckGrade.Refusal, RhinoReason.Taken, (job.Renderer, held.Status), index))
            .ToSeq()));

    public static RenderCheck GpuAvailable { get; } = Each(static (_, job, index) =>
        from id in job.Renderer.Id
        from cycles in CyclesSettings.PlugInId
        let safe = RhinoApp.IsSafeModeEnabled
        select Conversions.Present(safe && id == cycles, Found(CheckGrade.Caution, RhinoReason.Unavailable, (id, nameof(RhinoApp.IsSafeModeEnabled)), index)).ToSeq());

    public static RenderCheck AutoSaveOff { get; } = new(static _ => IO.lift(static () => Conversions.Present(
        SupportOptions.AutoSaveRenderings(),
        Found(CheckGrade.Caution, RhinoReason.Repeated, nameof(SupportOptions.AutoSaveRenderings)) with {
            Remedy = Some(new Remedy(LocalText.Of("Stop Rhino saving renderings").Local, IO.lift(static () => SupportOptions.SetAutoSaveRenderings(b: false)))),
        }).ToSeq()));

    // --- [FRAMING]

    public static RenderCheck ViewExists { get; } = Each(static (doc, job, index) => job.View.Match(
        Some: view => view.Exists(doc).Map(exists => Conversions.Present(!exists, Found(CheckGrade.Refusal, RhinoReason.Missing, view, index)).ToSeq()),
        None: static () => IO.pure(Seq<RenderFinding>())));

    public static RenderCheck OverscanPossible { get; } = Each(static (_, job, index) => IO.pure(Conversions.Present(
        job.Overscan > 0d && job.View.Exists(static view => view is RenderView.Snapshot),
        Found(CheckGrade.Refusal, RhinoReason.Unsupported, (job.View, job.Overscan), index)).ToSeq()));

    public static RenderCheck SizeValid { get; } = Each(static (doc, job, index) => RenderSettingsSource.Within(doc, job.Steps, job.Start switch {
        RenderStart.Full => RenderFraming.Extent.Read(doc)
            .Map(extent => Conversions.Present(extent is not { Width: > 0, Height: > 0 }, Found(CheckGrade.Refusal, RhinoReason.OutOfRange, extent, index)).ToSeq()),
        RenderStart.Region region => region.Framed(doc, (port, area) => IO.pure(area.Match(
            Succ: static _ => Seq<RenderFinding>(),
            Fail: error => Seq(Found(CheckGrade.Refusal, RhinoReason.OutOfRange, (region.Area, port.Viewport.Size), index, error))))),
    }));

    public static RenderCheck Memory(double share)
        => Each((doc, job, index) =>
            from read in RenderSettingsSource.Within(doc, job.Steps,
                from extent in RenderFraming.Extent.Read(doc)
                from request in ChannelRequest.Read(doc)
                select (Extent: extent, Request: request))
            from available in IO.lift(static () => GC.GetGCMemoryInfo().TotalAvailableMemoryBytes)
            let depth = RenderWindow.ChannelId(RenderWindow.StandardChannels.RGBA)
                .Cons(read.Request.Requested)
                .Map(RenderWindow.StandardChannelForGuid)
                .Filter(static channel => channel is not RenderWindow.StandardChannels.None)
                .Distinct()
                .Sum(static channel => new RenderChannel.Standard(channel).PixelBytes)
            let width = read.Extent.Width + 2d * double.Round(read.Extent.Width * job.Overscan, MidpointRounding.ToEven)
            let height = read.Extent.Height + 2d * double.Round(read.Extent.Height * job.Overscan, MidpointRounding.ToEven)
            let bytes = long.CreateSaturating(width * height * depth)
            select Conversions.Present(!double.IsFinite(share) || bytes > share * available, Found(CheckGrade.Caution, RhinoReason.OutOfMemory, (bytes, available, share), index)).ToSeq());

    // --- [OUTPUTS]

    public static RenderCheck OutputWritable { get; } = Outputs(static rows => rows.Bind(static row => row.Folder.Match(
        Succ: folder => row.Nearest.Exists(static existing => !existing.Attributes.HasFlag(FileAttributes.ReadOnly)) switch {
            true => Seq<RenderFinding>(),
            false => Seq(Found(CheckGrade.Refusal, RhinoReason.Unwritable, folder)),
        },
        Fail: error => Seq(Found(CheckGrade.Refusal, RhinoReason.Unwritable, row.Output.Folder, None, error)))));

    public static RenderCheck Space(long reserve, long required = 0L)
        => Outputs(rows => rows.Choose(row =>
            from folder in row.Folder.ToOption()
            from existing in row.Nearest
            from free in Try.lift(() => new DriveInfo(existing.FullName).AvailableFreeSpace).Run().ToOption()
            let total = long.CreateSaturating((Int128)reserve + required)
            where reserve < 0 || required < 0 || (Int128)free < (Int128)reserve + required
            select Found(CheckGrade.Refusal, RhinoReason.Unwritable, (folder, free, required: total))));

    // --- [LINKS]

    public static RenderCheck LinksReadable { get; } = Linked(static (doc, links, graph) =>
        links.Broken.Map(broken => Linked(doc, links, graph, broken.Link,
            Found(CheckGrade.Refusal, RhinoReason.Unreadable, (broken.Link.Name, Stored(broken.Link.Target)), None, broken.Error)))
        + links.Graph.Components.Cyclic.Map(cycle => {
            Seq<string> paths = cycle.Choose(Stored);
            RenderFinding failure = Found(CheckGrade.Refusal, RhinoReason.Unreadable, paths);
            return cycle.Head.Bind(model => toSeq(links.Graph.InEdges(model)).Head)
                .Map(edge => Linked(doc, links, graph, edge, failure)).IfNone(failure);
        }));

    public static RenderCheck LinksCurrent { get; } = Linked(static (doc, links, graph) =>
        links.Stale.Map(stale => Linked(doc, links, graph, stale, Found(CheckGrade.Caution, RhinoReason.Mismatched, (stale.Name, Stored(stale.Target)))))
        + links.Mismatched.Map(row => Linked(doc, links, graph, row.Link,
            Found(CheckGrade.Caution, RhinoReason.Mismatched, (row.Link.Name, row.Link.UnitSystem, Stored(row.Link.Target), row.FileUnit))))
        + Conversions.Present(
            links.Graph.EdgeCount > 0 && doc.LinkedInstanceDefinitionUpdate is LinkedInstanceDefinitionUpdateStyle.Prompt,
            Found(CheckGrade.Caution, RhinoReason.Declined, LinkedInstanceDefinitionUpdateStyle.Prompt) with {
                Remedy = Some(new Remedy(LocalText.Of("Update linked blocks without asking").Local,
                    IO.lift(() => ignore(doc.LinkedInstanceDefinitionUpdate = LinkedInstanceDefinitionUpdateStyle.AlwaysUpdate)))),
            }).ToSeq());

    private static RenderFinding Linked(RhinoDoc doc, LinkClosure links, DefinitionGraph graph, DefinitionLink link, RenderFinding finding) {
        Seq<Guid> Roots(DefinitionLink edge, HashSet<LinkedModel> seen)
            => edge.Source == links.Root ? Seq(edge.Definition)
                : seen.Contains(edge.Source) ? []
                : toSeq(links.Graph.InEdges(edge.Source)).Bind(parent => Roots(parent, seen.Add(edge.Source)));

        Seq<Guid> Placed(Guid id, HashSet<Guid> seen)
            => seen.Contains(id) || !graph.Nesting.ContainsVertex(id) ? []
                : graph.Placements.Find(id).IfNone([]) + toSeq(graph.Nesting.OutEdges(id)).Bind(parent => Placed(parent.Target, seen.Add(id)));

        Seq<Guid> definitions = Roots(link, HashSet<LinkedModel>()).Distinct().Strict();
        return finding with {
            Objects = definitions.Bind(id => Placed(id, HashSet<Guid>())).Distinct().Strict(),
            Asset = Stored(link.Target),
            Owner = Conversions.Present(link.Name),
            Remedy = Some(link.Outdated
                ? new Remedy(LocalText.Of("Update linked block").Local, Reload())
                : new Remedy(LocalText.Of("Locate linked block").Local, Relink())),
        };

        IO<InstanceDefinition> Definition(Guid id)
            => use(IO.lift(() => Conversions.Required(doc.InstanceDefinitions.Find(id, ignoreDeletedInstanceDefinitions: true), subject: id)));

        IO<Unit> Reload()
            => definitions.MapM(id => Definition(id).Bind(row => Calls.Accepted(() => doc.InstanceDefinitions.RefreshLinkedBlock(row))))
                .Map(static _ => unit).Bracket().OnMainThread;

        IO<Unit> Relink()
            => link.Source != links.Root
                ? Located(doc, LocalText.Of("Linked block folder")) >> Reload()
                : (from row in Definition(link.Definition)
                   from files in FileBrowse.Asked(LocalText.Of("Locate {0}", link.Name), new FileRules(FileChoice.Open), None, many: false, Some(doc))
                   from path in IO.lift(files.Head.ToFin(Errors.Cancelled))
                   from changed in Plans.Reconcile(doc, [new PlannedDefinition.FromFile(DefinitionMetadata.Of(row), path) {
                       Update = row.UpdateType,
                       Layers = row.LayerStyle,
                       SkipNested = row.SkipNestedLinkedDefinitions,
                       Paths = Conversions.Present(row.SourceArchiveRelativePath).IsSome ? PathStyle.Relative : PathStyle.Absolute,
                   }])
                   select unit).Bracket().OnMainThread;
    }

    // --- [CONTENT]

    public static RenderCheck TexturesFound { get; } = new(static plan =>
        RenderSettingsSource.Read(plan.Document, scope =>
            use(() => scope.Settings.GroundPlane).Bind(ground => IO.lift(() => Missing(plan.Document, scope.Settings, ground)))).OnMainThread);

    private static Seq<RenderFinding> Missing(RhinoDoc doc, RenderSettings settings, GroundPlane ground) {
        Func<RenderContent, Seq<(string Path, Option<Guid> Texture)>> files = memo<RenderContent, Seq<(string, Option<Guid>)>>(
            static content => Files(content).Distinct().Strict());

        Seq<(string Path, Option<Guid> Texture)> Assets(RhinoObject item)
            => FrameLayers.Materials(item).Bind(paint => files(paint))
                + Seq(Optional(item.GetMaterial(frontMaterial: true)), Optional(item.GetMaterial(frontMaterial: false))).Somes().Distinct().Bind(static paint =>
                    Conversions.Rows(paint.GetTextures()).Choose(static texture => {
                        using (texture)
                            return Conversions.Present(texture.FileName).Map(static path => (Path: path, Texture: Option<Guid>.None));
                    }).Strict());

        Seq<RenderContent> surroundings = toSeq(Enum.GetValues<RenderSettings.EnvironmentUsage>())
            .Choose(usage => Optional<RenderContent>(settings.RenderEnvironment(usage, RenderSettings.EnvironmentPurpose.ForRendering)))
            + Conversions.Present(ground.Enabled, ground.MaterialInstanceId).Bind(id => Optional<RenderContent>(doc.RenderMaterials.Find(id))).ToSeq();

        Seq<(string Path, Option<Guid> Texture, Seq<Guid> Objects, Option<string> Owner)> surfaces = FrameLayers.Members(FrameLayers.Objects(doc))
            .Bind(row => Assets(row.Item).Map(asset => (asset.Path, asset.Texture, row.Objects, Owner: row.Name)));
        Seq<(string Path, Option<Guid> Texture, Seq<Guid> Objects, Option<string> Owner)> world = surroundings.Distinct().Bind(content => files(content)
            .Map(asset => (asset.Path, asset.Texture, Objects: Seq<Guid>(), Owner: Conversions.Present(content.Name))));

        return toSeq((surfaces + world).GroupBy(static row => Utilities.ExpandEnvVarsInFileName(row.Path), StringComparer.OrdinalIgnoreCase))
            .Filter(rows => Conversions.Present(Utilities.FindFile(doc, rows.Key)).IsNone)
            .Map(rows => {
                Seq<Guid> targets = toSeq(rows).Choose(static row => row.Texture).Distinct().Strict();
                return Found(CheckGrade.Caution, RhinoReason.Missing, rows.Key) with {
                    Asset = Some(rows.Key),
                    Owner = toSeq(rows).Choose(static row => row.Owner).Head,
                    Objects = toSeq(rows).Bind(static row => row.Objects).Distinct().Strict(),
                    Remedy = Some(new Remedy(LocalText.Of("Locate and relink textures").Local, Relink(doc, rows.Key, targets))),
                };
            }).Strict();
    }

    private static Seq<(string Path, Option<Guid> Texture)> Files(RenderContent content) {
        Seq<RenderContent> children = toSeq(LanguageExt.List.unfold(Optional(content.FirstChild),
            static child => child.Map(static held => (held, Optional(held.NextSibling)))));
        return Conversions.Rows(content.FilesToEmbed).Choose(static path => Conversions.Present(path)).Map(static path => (Path: path, Texture: Option<Guid>.None))
            + Optional(content as RenderTexture).Bind(static texture => Conversions.Present(texture.Filename).Map(path => (Path: path, Texture: Some(texture.Id)))).ToSeq()
            + children.Bind(Files);
    }

    private static IO<Unit> Located(RhinoDoc doc, Rhino.UI.LocalizeStringPair title)
        => FileBrowse.Asked(title, new FileRules(FileChoice.Folder), None, many: false, Some(doc))
            .Bind(folders => folders.MapM(folder => IO.lift(() => Fault.Unless(
                FileSettings.GetSearchPaths().Contains(folder.To(), StringComparer.OrdinalIgnoreCase) || FileSettings.AddSearchPath(folder.To(), -1) >= 0,
                RhinoReason.Declined, folder))))
            .Map(static _ => unit).OnMainThread;

    private static IO<Unit> Relink(RhinoDoc doc, string path, Seq<Guid> targets) {
        bool Matches(Texture texture) => string.Equals(Utilities.ExpandEnvVarsInFileName(texture.FileName), path, StringComparison.OrdinalIgnoreCase);

        IO<Unit> Replaced(Material original, FileReference reference)
            => (from staged in use(() => new Material(original))
                from textures in Scopes.Acquired(Calls.Many(staged.GetTextures, minimum: 0))
                let missing = textures.Filter(Matches).Strict()
                from edited in IO.lift(() => missing.Iter(texture => texture.FileReference = reference))
                from applied in unless(missing.IsEmpty, Calls.Accepted(() => doc.Materials.Modify(staged, original.Index, quiet: true))).As()
                select unit).Bracket();

        return (from legacy in IO.lift(() => Conversions.Rows(doc.Materials)
                    .Filter(static paint => !paint.IsDeleted && !paint.IsReference && paint.RenderMaterialInstanceId == Guid.Empty)
                    .Filter(paint => Conversions.Rows(paint.GetTextures()).Map(texture => {
                        using (texture) return Matches(texture);
                    }).Strict().Exists(identity)).Strict())
                from resolved in targets.IsEmpty && legacy.IsEmpty
                    ? Located(doc, LocalText.Of("Texture folder")) >> IO.lift(() => Conversions.Present(Utilities.FindFile(doc, Path.GetFileName(path.Replace('\\', '/'))))
                        .ToFin(Fault.Of(RhinoReason.Missing, path)))
                    : FileBrowse.Asked(LocalText.Of("Locate {0}", Path.GetFileName(path)), new FileRules(FileChoice.Open), None, many: false, Some(doc))
                        .Bind(files => IO.lift(files.Head.Map(static file => file.To()).ToFin(Errors.Cancelled)))
                from changed in targets.MapM(id => Calls.Of(() => RenderContent.FromId(doc, id)).Bind(texture =>
                    Contents.Edit(texture, RenderContent.ChangeContexts.Program,
                        Step.Write<RenderContent>(content => IO.lift(() => ignore(content.Filename = resolved))))))
                from reference in use(Calls.Of(() => FileReference.CreateFromFullPath(resolved)))
                from written in legacy.MapM(paint => Replaced(paint, reference))
                select unit).Bracket().OnMainThread;
    }

    public static RenderCheck FontsFound { get; } = new(static plan => Fonts.Missing(plan.Document).Map(static fonts =>
        fonts.RhinoCount.Filter(static count => count > 0u).Map(static count => Found(CheckGrade.Caution, RhinoReason.Missing, count)).ToSeq()
        + fonts.CandidateNames.Map(static name => Found(CheckGrade.Caution, RhinoReason.Missing, name))));

    // --- [SETS]

    public static Seq<RenderCheck> Standard(long reserve = 256L << 20, double share = 0.8d, params Seq<StandardCheck> without)
        => toSeq(StandardCheck.Items).Filter(kind => !without.Exists(left => left == kind)).Map(kind => kind.Check(reserve, share));

    // --- [ROWS]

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
            from links in Links.Closure(new LinkedModel.Opened(plan.Document.RuntimeSerialNumber))
            from graph in DefinitionGraph.Read(plan.Document)
            select find(plan.Document, links, graph));

    private static Option<string> Stored(LinkedModel model)
        => model switch {
            LinkedModel.Opened or LinkedModel.Missing => None,
            LinkedModel.Stored { Path: var path } => Some(path.To()),
        };
}
