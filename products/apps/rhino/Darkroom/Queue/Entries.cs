using System.Drawing;
using System.Text.Json;
using Darkroom.Output;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Render.Settings;
using Rhino;
using Rhino.Render;
using Thinktecture.Collections;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record FrameSpan {
    private FrameSpan(Option<Seq<SequenceNumber>> animation) => Animation = animation;

    private Option<Seq<SequenceNumber>> Animation { get; }

    public Seq<SequenceNumber> Numbers => Animation.IfNone(Seq(SequenceNumber.MinValue));

    public Option<SequenceNumber> Named(SequenceNumber frame) => Animation.Map(_ => frame);

    public static Fin<FrameSpan> Of(Option<SunWindow> sun)
        => sun.Traverse(static window => toSeq(Enumerable.Range(0, window.Frames.Count)).Traverse(SequenceNumber.Validated).As()).As()
            .Map(static animation => new FrameSpan(animation));
}

internal sealed record QueuedEntry(bool Renders, RenderSettings.RenderingSources Source, Option<string> View, Size Extent) {
    public Option<float> Clay { get; init; }
    public double Overscan { get; init; }
    public Option<RenderRegion> Region { get; init; }
    public Option<SunWindow> Sun { get; init; }

    public string Label => View.IfNone(Source.ToString);
}

internal sealed record QueuePlacement(RenderSettings.RenderingSources Source) {

    // --- [STATE]

    public static QueuePlacement Active { get; } = new(RenderSettings.RenderingSources.ActiveViewport);

    public Option<string> View { get; init; }
    public Option<SunWindow> Sun { get; init; }
}

internal sealed record QueueState(Seq<QueuedEntry> Entries) {
    private static readonly DictionaryCodec<QueueState> s_codec = ArchivableDictionaries.Json<QueueState>(nameof(QueueState), 3);

    public static IO<QueueState> Read(RhinoDoc doc)
        => ArchivableDictionaries.Read(RenderSettingsSource.Dictionary(doc), s_codec).Map(static held => held.IfNone(static () => new QueueState([])));

    public IO<Unit> Written(RhinoDoc doc) => ArchivableDictionaries.Write(RenderSettingsSource.Dictionary(doc), s_codec, this);
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
internal abstract partial record QueueEdit {
    public IO<QueueState> Committed(RhinoDoc doc)
        => from prior in QueueState.Read(doc)
           let next = Applied(toSeq(prior.Entries))
           from committed in when(!next.Touched.IsEmpty, Commits.Commit(
                   doc, $"{GetType().Name} {string.Join(", ", next.Touched.Map(static entry => entry.Label))}", new RedrawPolicy.Silent(), next.Queue.Written(doc))
               .Map(static _ => unit)).As()
           select next.Queue;

    private (QueueState Queue, Seq<QueuedEntry> Touched) Applied(Seq<QueuedEntry> prior)
        => Switch(prior,
            add: static (held, add) => {
                Seq<QueuedEntry> fresh = toSeq(add.Entries.Except(held, new ProjectionEqualityComparer<QueuedEntry, QueuedEntry>(static entry => entry with { Renders = false }))).Strict();
                return (new QueueState(held + fresh), fresh);
            },
            remove: static (held, remove) => {
                (Seq<(QueuedEntry Entry, int Index)> removed, Seq<(QueuedEntry Entry, int Index)> remaining) = held.Map(static (entry, index) => (Entry: entry, Index: index)).Partition(row => remove.Indices.Contains(row.Index));
                return (new QueueState(remaining.Map(static row => row.Entry)), removed.Map(static row => row.Entry));
            },
            toggle: static (held, toggle) => (
                new QueueState(held.Map((entry, index) => index == toggle.Index ? entry with { Renders = toggle.Renders } : entry)),
                held.At(toggle.Index).Filter(entry => entry.Renders != toggle.Renders).ToSeq()));

    public sealed record Add(Seq<QueuedEntry> Entries) : QueueEdit;

    public sealed record Remove(HashSet<int> Indices) : QueueEdit;

    public sealed record Toggle(int Index, bool Renders) : QueueEdit;
}

internal sealed record QueueOutput<TPath>(OutputTarget Target, OutputName Name, TPath Path) {
    public Option<OutputVersion> Version
        => Name.Version.Switch(unversioned: static _ => Option<OutputVersion>.None, pinned: static pinned => Some(pinned.Version), next: static _ => Option<OutputVersion>.None);
}

internal sealed record QueueEntry<TPath>(
    QueuedEntry Queued, RenderSettings Settings, string Folder, NamePart Stem, bool Overwrite, FrameSpan Frames, Seq<QueueOutput<TPath>> Outputs) {
    public UInt128 Key { get; } = ContentKeys.Of("queue-entry", hash => hash.Bytes(JsonSerializer.SerializeToUtf8Bytes(
        new QueueJob.Entry(Queued, Folder, Stem, Overwrite, [.. Outputs.Map(static output =>
            new QueueJob.Output(SequenceNumber.MinValue, output.Target, output.Name.Scope, None, output.Name.Parts)).Distinct()]), ArchivableDictionaries.Options)));

    public Fin<OverscanFrame> Rendered => PixelExtent.Validated(Queued.Extent.Width, Queued.Extent.Height).Bind(extent => OverscanFrame.Around(extent, Queued.Overscan));

    public QueueEntry<TPlaced> Placed<TPlaced>(Seq<QueueOutput<TPlaced>> outputs) => new(Queued, Settings, Folder, Stem, Overwrite, Frames, outputs);
}

internal sealed record RenderBatch(Seq<QueueEntry<OutputPath>> Entries) {
    public long Frames => Entries.Sum(static entry => (long)entry.Frames.Numbers.Count);

    public static IO<RenderBatch> Placed(RhinoDoc doc, Seq<QueueEntry<Unit>> entries, bool overwrite)
        => from groups in Products.Each(toSeq(entries.GroupBy(entry => (entry.Folder, entry.Stem, Overwrite: entry.Overwrite || overwrite))).Map(batch =>
            from files in IO.pure(from entry in toSeq(batch) from output in entry.Outputs select (entry.Key, Output: output))
            from placed in Destinations.Resolve(doc, new OutputFolder.Absolute(batch.Key.Folder), new Stem.Literal(batch.Key.Stem), batch.Key.Overwrite, OutputConvention.Default,
                files.Map(static file => file.Output.Name))
            select files.Zip(placed, static (file, row) => (file.Key, Output: new QueueOutput<OutputPath>(file.Output.Target, row.Name, row.Path)))))
           let outputs = groups.Bind(static batch => batch).ToLookup(static row => row.Key, static row => row.Output)
           select new RenderBatch(entries.Map(entry => entry.Placed(toSeq(outputs[entry.Key]))));
}

internal sealed record QueuePlan {

    // --- [STATE]

    private QueuePlan(OutputCapture capture, Seq<QueueEntry<Unit>> entries) => (Capture, Entries) = (capture, entries);

    public OutputCapture Capture { get; }
    public Seq<QueueEntry<Unit>> Entries { get; }

    // --- [PLANS]

    public static Fin<QueuePlan> Of(OutputCapture capture, Option<string> saved, RenderSettings settings, Seq<QueuedEntry> entries)
        => from location in (capture.Folder.Of(saved), capture.Stem.Of(saved), toSeq(capture.Targets).Traverse(static target => Fault.Unless(target.FileFormat.Depths.Exists(depth => depth == target.ColorDepth), DarkroomReason.ColorDepth, (target.FileFormat.Key, target.ColorDepth.Key))).As())
            .Apply(static (folder, stem, _) => (Folder: folder, Stem: stem)).As()
           from planned in entries.Map(static (entry, index) => (Entry: entry, Index: index)).Traverse(held =>
                   (held.Entry.View.Traverse(NamePart.Validated).As(), FrameSpan.Of(held.Entry.Sun))
                       .Apply((scope, frames) => new QueueEntry<Unit>(held.Entry, settings, location.Folder, location.Stem, capture.Overwrite, frames, capture.Names(scope.ToSeq())))
                       .As()
                       .MapFail(error => Fault.Of(DarkroomReason.Unplanned, held.Entry.Label, held.Index, error)))
               .As()
           from unique in Conversions.Unique(planned, static entry => entry.Key)
           select new QueuePlan(capture, unique);

    public IO<RenderBatch> Resolved(RhinoDoc doc, Option<QueueProgress> resumed)
        => RenderBatch.Placed(doc, Entries.Map(entry => {
            Option<EntryProgress> prior = resumed.Bind(record => record.Entries.Find(entry.Key));
            return entry.Placed(
                from frame in entry.Frames.Numbers
                from output in entry.Outputs
                select output with {
                    Name = output.Name with {
                        Number = entry.Frames.Named(frame),
                        Version = prior.Bind(held => held.Versions.Find(row => row.Scope == output.Name.Scope))
                            .Match<OutputVersioning>(Some: static row => new OutputVersioning.Pinned(row.Number), None: static () => new OutputVersioning.Next()),
                    },
                });
        }), resumed.IsSome);
}
