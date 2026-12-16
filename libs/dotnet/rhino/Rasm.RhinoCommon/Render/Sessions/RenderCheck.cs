using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.Traversals;
using Rasm.UI.Editing.Properties;
using Rhino;
using Rhino.ApplicationSettings;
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
            let pixels = (long)(read.Extent.Width + 2 * (int)double.Round(read.Extent.Width * job.Overscan, MidpointRounding.ToEven))
                * (read.Extent.Height + 2 * (int)double.Round(read.Extent.Height * job.Overscan, MidpointRounding.ToEven))
            let bytes = pixels * depth
            select Conversions.Present(bytes > share * available, Found(CheckGrade.Caution, RhinoReason.OutOfMemory, (bytes, available, share), index)).ToSeq());

    // --- [OUTPUTS]

    public static RenderCheck OutputWritable { get; } = Outputs(static rows => rows.Bind(static row => row.Folder.Match(
        Succ: folder => row.Nearest.Exists(static existing => !existing.Attributes.HasFlag(FileAttributes.ReadOnly)) switch {
            true => Seq<RenderFinding>(),
            false => Seq(Found(CheckGrade.Refusal, RhinoReason.Unwritable, folder)),
        },
        Fail: error => Seq(Found(CheckGrade.Refusal, RhinoReason.Unwritable, row.Output.Folder, None, error)))));

    public static RenderCheck Space(long reserve)
        => Outputs(rows => rows.Choose(row =>
            from folder in row.Folder.ToOption()
            from existing in row.Nearest
            from free in Try.lift(() => new DriveInfo(existing.FullName).AvailableFreeSpace).Run().ToOption()
            where free < reserve
            select Found(CheckGrade.Refusal, RhinoReason.Unwritable, (folder, free, reserve))));

    // --- [LINKS]

    public static RenderCheck LinksReadable { get; } = Linked(static (_, links) =>
        links.Broken.Map(static broken => Found(CheckGrade.Refusal, RhinoReason.Unreadable, (broken.Link.Name, Stored(broken.Link.Target)), None, broken.Error))
        + links.Graph.Components.Cyclic.Map(static cycle => Found(CheckGrade.Refusal, RhinoReason.Unreadable, cycle.Choose(Stored))));

    public static RenderCheck LinksCurrent { get; } = Linked(static (doc, links) =>
        links.Stale.Map(stale => Found(CheckGrade.Caution, RhinoReason.Mismatched, (stale.Name, Stored(stale.Target))) with {
            Remedy = Some(new Remedy(LocalText.Of("Update linked blocks").Local, Links.Update(doc, [new LinkRepair.Reload()]).Map(static _ => unit))),
        })
        + links.Mismatched.Map(static row => Found(CheckGrade.Caution, RhinoReason.Mismatched, (row.Link.Name, row.Link.UnitSystem, Stored(row.Link.Target), row.FileUnit)))
        + Conversions.Present(
            links.Graph.EdgeCount > 0 && doc.LinkedInstanceDefinitionUpdate is LinkedInstanceDefinitionUpdateStyle.Prompt,
            Found(CheckGrade.Caution, RhinoReason.Declined, LinkedInstanceDefinitionUpdateStyle.Prompt) with {
                Remedy = Some(new Remedy(LocalText.Of("Update linked blocks without asking").Local,
                    IO.lift(() => ignore(doc.LinkedInstanceDefinitionUpdate = LinkedInstanceDefinitionUpdateStyle.AlwaysUpdate)))),
            }).ToSeq());

    // --- [CONTENT]

    public static RenderCheck TexturesFound { get; } = new(static plan => IO.lift(() => toSeq(Conversions.Rows(plan.Document.Objects)
            .Filter(static held => !held.IsDeleted)
            .Bind(static held => Conversions.Rows(held.GetMaterial(frontMaterial: true).GetTextures())
                .Choose(static texture => Conversions.Present(texture.FileName))
                .Map(name => (File: Utilities.ExpandEnvVarsInFileName(name), Object: held.Id)))
            .GroupBy(static row => row.File, StringComparer.OrdinalIgnoreCase))
        .Filter(group => Conversions.Present(Utilities.FindFile(plan.Document, group.Key)).IsNone)
        .Map(group => Found(CheckGrade.Caution, RhinoReason.Missing, group.Key) with {
            Objects = toSeq(group.Select(static row => row.Object).Distinct()).Strict(),
            Remedy = Some(new Remedy(LocalText.Of("Find textures in a folder").Local,
                FileBrowse.Asked(LocalText.Of("Texture folder"), new FileRules(FileChoice.Folder), None, many: false, Some(plan.Document))
                    .Bind(static folders => folders.MapM(static folder => IO.lift(() => FileSettings.AddSearchPath(folder.To(), -1))))
                    .Map(static _ => unit))),
        })
        .Strict()));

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

    private static RenderCheck Linked(Func<RhinoDoc, LinkClosure, Seq<RenderFinding>> find)
        => new(plan => Links.Closure(new LinkedModel.Opened(plan.Document.RuntimeSerialNumber)).Map(links => find(plan.Document, links)));

    private static Option<string> Stored(LinkedModel model)
        => model switch {
            LinkedModel.Opened => None,
            LinkedModel.Stored { Path: var path } => Some(path),
        };
}
