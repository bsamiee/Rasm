using Darkroom.Chain;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Annotation;
using Rasm.RhinoCommon.Blocks;
using Rasm.RhinoCommon.Document.Tables;
using Rasm.RhinoCommon.Objects;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.DocObjects;
using Rhino.PlugIns;
using Rhino.Render;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Preflight(Seq<Error> Refusals, Seq<Error> Cautions, Map<int, ulong> Memory) {

    // --- [CHECKS]

    public static IO<Preflight> Check(QueueContext context, RhinoDoc doc, QueuePlan plan, QueueTarget target)
        => from statistics in DocumentStatistics.Read(doc)
           from links in Links.Closure(new LinkedModel.Opened(doc.RuntimeSerialNumber))
           let prompts = doc.LinkedInstanceDefinitionUpdate is LinkedInstanceDefinitionUpdateStyle.Prompt
           from named in NamedTable.Read(doc, [NamedViews.Table, Snapshots.Table])
           from chain in ChainState.Read(doc)
           from channels in RenderSettingsSource.Read(doc, scope =>
               (from held in use(() => scope.Settings.RenderChannels)
                select (held.Mode is RenderChannels.Modes.Custom ? toSeq(held.CustomList) : Seq<Guid>())
                    .Traverse(static K<Option, RenderWindow.StandardChannels> (id) => RenderWindow.StandardChannelForGuid(id) switch {
                        RenderWindow.StandardChannels.None => Option<RenderWindow.StandardChannels>.None,
                        var channel => Some(channel),
                    }).As()
                    .Map(custom => RenderWindow.StandardChannels.RGBA.Cons(custom + chain.Needs.Map(static role => role.Channel)).Bind(Channels.Components).Distinct().Strict())).Bracket())
           from run in target.RendersHere ? QueueProgress.Observed(context).Map(static observed => Some(observed.State)) : IO.pure(Option<RunState>.None)
           from rhinoRender in Cycles.PlugInId
           from host in IO.lift(() => Utilities.DefaultRenderPlugInId switch {
               var renderer => (
                   Renderer: renderer,
                   RhinoRender: rhinoRender,
                   Installed: PlugIn.PlugInExists(renderer, out _, out _),
                   SafeMode: RhinoApp.IsSafeModeEnabled,
                   AutoSaved: SupportOptions.AutoSaveRenderings(),
                   Untitled: Conversions.Rows(RhinoDoc.OpenDocuments()).Filter(static open => open.Modified && Conversions.Present(open.Path).IsNone).Map(static open => open.RuntimeSerialNumber).Strict()),
           })
           from disk in Measured(doc, plan, target)
           from textures in IO.lift(() => Textured(doc))
           from fonts in Annotations.MissingFonts(doc)
           select Judged(target, plan, doc, named, statistics, links, prompts, channels, run, host, disk, textures, fonts);

    // --- [READS]

    private static Seq<Error> Entered(RhinoDoc doc, Seq<NamedEntry> named, QueueEntry<Unit> entry, int index)
        => (Held(doc, named, entry.Queued) ? [] : Seq<Error>(Fault.Of(DarkroomReason.Unviewed, entry.Queued.Label, index)))
        + (entry.Queued.Overscan is 0d || entry.Queued.Source is RenderSettings.RenderingSources.ActiveViewport
            ? []
            : Seq<Error>(Fault.Of(DarkroomReason.Overscan, entry.Queued.Label, index)))
        + entry.Rendered.Match(Succ: static _ => Seq<Error>(), Fail: error => Seq<Error>(Fault.Of(DarkroomReason.Unsized, entry.Queued.Label, index, error)));

    private static bool Held(RhinoDoc doc, Seq<NamedEntry> named, QueuedEntry entry)
        => entry.Source switch {
            RenderSettings.RenderingSources.ActiveViewport => doc.Views.ActiveView is not null,
            RenderSettings.RenderingSources.SpecificViewport => entry.View.Exists(name => doc.Views.Find(name, compareCase: false) is not null),
            RenderSettings.RenderingSources.NamedView => entry.View.Exists(name => NamedViews.Table.Find(named, name).IsSome),
            RenderSettings.RenderingSources.SnapShot => entry.View.Exists(name => Snapshots.Table.Find(named, name).IsSome),
        };

    private static IO<Disk> Measured(RhinoDoc doc, QueuePlan plan, QueueTarget target)
        => from saved in IO.lift(() => Conversions.Present(doc.Path))
           from output in plan.Capture.Folder.Of(saved)
               .Traverse(folder => target.RendersHere ? Volume.Of(folder).Map(static volume => Some(volume)) : IO.pure(Option<Volume>.None))
               .As()
           from package in target is QueueTarget.Packaged held
               ? held.Folder.Of(saved).Traverse(Volume.Of).As().Map(Some)
               : IO.pure(Option<Fin<Volume>>.None)
           select new Disk(output, package);

    private static Textures Textured(RhinoDoc doc)
        => Conversions.Rows(doc.Materials).Filter(static material => !material.IsDeleted).Strict() switch {
            var materials => new Textures(
                Paths(materials).Filter(path => Conversions.Present(Utilities.FindFile(doc, path)).IsNone),
                Paths(materials.Filter(static material => Conversions.Present(material.RenderMaterialInstanceId).IsNone))),
        };

    private static Seq<string> Paths(Seq<Material> materials)
        => materials.Bind(static material => Conversions.Rows(material.GetTextures())).Choose(static texture => Conversions.Present(texture.FileName)).Distinct().Strict();

    // --- [JUDGMENT]

    private static Preflight Judged(
        QueueTarget target, QueuePlan plan, RhinoDoc doc, Seq<NamedEntry> named, DocumentStatistics statistics, LinkClosure links, bool prompts,
        Option<Seq<RenderWindow.StandardChannels>> channels, Option<RunState> run,
        (Guid Renderer, Guid RhinoRender, bool Installed, bool SafeMode, bool AutoSaved, Seq<uint> Untitled) host, Disk disk, Textures textures, MissingFontReading fonts)
        => new(
            (plan.Entries.IsEmpty ? Seq<Error>(Fault.Of(DarkroomReason.NoActiveEntries, doc.Name)) : [])
            + plan.Entries.Map((entry, index) => Entered(doc, named, entry, index)).Flatten()
            + disk.Output.Match(Succ: static held => held.ToSeq().Bind(static volume => volume.Refusals(None)), Fail: static error => Seq(error))
            + links.Broken.Choose(static broken => Stored(broken.Link.Target).Map<Error>(file => Fault.Of(DarkroomReason.Unreadable, (broken.Link.Name, file), inner: broken.Error)))
            + (target.RendersHere
                ? (host.Installed ? [] : Seq<Error>(Fault.Of(DarkroomReason.Renderer, host.Renderer)))
                    + (host.AutoSaved ? [] : Seq<Error>(Fault.Of(DarkroomReason.Off, nameof(SupportOptions.AutoSaveRenderings))))
                : [])
            + run.Bind(static state => state.Free.Match(Succ: static _ => Option<Error>.None, Fail: Some)).ToSeq()
            + (target.Quits ? host.Untitled.Map<Error>(static serial => Fault.Of(DarkroomReason.Edited, serial)) : [])
            + (target is QueueTarget.Packaged && prompts ? Seq<Error>(Fault.Of(DarkroomReason.Unattended, LinkedInstanceDefinitionUpdateStyle.Prompt)) : [])
            + disk.Package.ToSeq().Bind(volume => volume.Match(Succ: held => held.Refusals(statistics.FileLength), Fail: static error => Seq(error))),
            links.Stale.Choose(static link => Stored(link.Target).Map<Error>(file => Fault.Of(DarkroomReason.Stale, (link.Name, file))))
            + links.Graph.Condensed.Cycles.Map<Error>(static files => Fault.Of(DarkroomReason.Cyclic, files.Choose(Stored)))
            + links.Mismatched.Choose(static row => Stored(row.Link.Target).Map<Error>(file =>
                Fault.Of(DarkroomReason.UnitMismatch, (row.Link.Name, row.Link.UnitSystem, file, row.FileUnits))))
            + textures.Absent.Map<Error>(static path => Fault.Of(DarkroomReason.Texture, path))
            + fonts.RhinoCount.Filter(static count => count > 0u)
                .Map<Error>(static count => new Fault<RhinoReason>($"Missing document fonts reported by Rhino ({count})", None)).ToSeq()
            + fonts.CandidateNames.Map<Error>(static name => new Fault<RhinoReason>($"Possibly missing font \"{name}\"", None))
            + (target.RendersHere
                ? (host.SafeMode && host.Renderer == host.RhinoRender ? Seq<Error>(Fault.Of(DarkroomReason.Cpu, nameof(Cycles))) : [])
                : (textures.Unpacked + toSeq(links.Graph.Edges).Choose(static link => Stored(link.Target))).Distinct().Map<Error>(static path => Fault.Of(DarkroomReason.Uncopied, path))),
            toMap(plan.Entries.Map((entry, index) => from frame in entry.Rendered.ToOption() from components in channels select (index, QueueEstimate.Memory(statistics, frame.Padded, components))).Somes()));

    private static Option<string> Stored(LinkedModel model) => model.Switch(opened: static _ => Option<string>.None, stored: static stored => Some(stored.Path));

    private sealed record Disk(Fin<Option<Volume>> Output, Option<Fin<Volume>> Package);

    private sealed record Volume(string Folder, bool Writable, Option<long> Free) {
        private const long Floor = 256L << 20;

        public Seq<Error> Refusals(Option<long> copy)
            => (Writable ? [] : Seq<Error>(Fault.Of(RhinoReason.Unwritable, Folder)))
            + Free.Filter(static free => free < Floor).Map<Error>(free => Fault.Of(DarkroomReason.Reserve, (Folder, free, Floor))).ToSeq()
            + (from free in Free from size in copy where size > free select (Error)Fault.Of(DarkroomReason.Space, (Folder, free, size))).ToSeq();

        public static IO<Volume> Of(string folder)
            => IO.lift(() => toSeq(LanguageExt.List.unfold(Some(new DirectoryInfo(folder)), static current =>
                current.Map(static held => (held, Optional(held.Parent))))).Find(static parent => parent.Exists)).Bind(found => found.Match(
                Some: existing => IO.lift(() => Some(new DriveInfo(existing.FullName).AvailableFreeSpace))
                    .Catch(static error => error.HasException<ArgumentException>(), static _ => IO.pure(Option<long>.None))
                    .Map(free => new Volume(folder, !existing.Attributes.HasFlag(FileAttributes.ReadOnly), free)),
                None: () => IO.pure(new Volume(folder, Writable: false, Free: None))));
    }

    private sealed record Textures(Seq<string> Absent, Seq<string> Unpacked);
}
