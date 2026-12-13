using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Schema;
using System.Text.Json.Serialization.Metadata;
using Darkroom.Output;
using Rasm.Imaging.Files;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Render.Settings;
using Rhino;
using Rhino.Render;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record QueueJob(int RhinoVersion, string Copy, Seq<QueueJob.Entry> Entries) {

    // --- [SCHEMA]

    internal static readonly JsonTypeInfo<QueueJob> s_info = ArchivableDictionaries.Info<QueueJob>();

    private static readonly JsonTypeInfo<JsonObject> s_stored = ArchivableDictionaries.Info<JsonObject>();

    internal sealed record Entry(QueuedEntry Queued, string Folder, NamePart Stem, bool Overwrite, Seq<Output> Outputs);

    internal sealed record Output(SequenceNumber Frame, OutputTarget Target, Seq<NamePart> Scope, Option<OutputVersion> Version, Seq<NamePart> Parts);

    // --- [OUTBOUND]

    internal static QueueJob Of(RenderBatch batch, string copy)
        => new(RhinoApp.ExeVersion, copy, [.. batch.Entries.Map(static entry => Entried(entry, entry.Outputs.Map(static output => new Output(
            output.Name.Number.IfNone(SequenceNumber.MinValue), output.Target, output.Name.Scope,
            output.Name.Version is OutputVersioning.Pinned pinned ? Some(pinned.Version) : None, output.Name.Parts))))]);

    internal static Entry Identity<TPath>(QueueEntry<TPath> entry)
        => Entried(entry, entry.Outputs.Map(static output => (output.Target, output.Name.Scope, output.Name.Parts)).Distinct()
            .Map(static output => new Output(SequenceNumber.MinValue, output.Target, output.Scope, None, output.Parts)));

    private static Entry Entried<TPath>(QueueEntry<TPath> entry, Seq<Output> outputs) => new(entry.Queued, entry.Folder, entry.Stem, entry.Overwrite, [.. outputs]);

    // --- [INBOUND]

    internal IO<RenderBatch> Batch(RhinoDoc doc)
        => from settings in use(RenderSettingsSource.Snapshot(doc))
           from entries in IO.lift(Entries.Map(static (entry, index) => (Entry: entry, Index: index))
               .Traverse(held => Planned(held.Entry, settings).MapFail(error => Fault.Of(DarkroomReason.Unplanned, held.Entry.Queued.Label, held.Index, error)))
               .As()
               .Bind(static entries => Conversions.Unique(entries, static entry => entry.Key)))
           from batch in RenderBatch.Placed(doc, entries, overwrite: true)
           select batch;

    private static Fin<QueueEntry<Unit>> Planned(Entry entry, RenderSettings settings)
        => from frames in FrameSpan.Of(entry.Queued.Sun)
           from outputs in toSeq(entry.Outputs).Map(static (output, index) => (Output: output, Index: index)).Traverse(held =>
                   Fault.Unless((int)held.Output.Frame < frames.Numbers.Count, DarkroomReason.Beyond, (held.Output.Frame, frames.Numbers.Count), held.Index)
                       .Map(_ => new QueueOutput<Unit>(held.Output.Target, new OutputName(
                           held.Output.Scope,
                           held.Output.Version.Match<OutputVersioning>(Some: static pinned => new OutputVersioning.Pinned(pinned), None: static () => new OutputVersioning.Unversioned()),
                           held.Output.Parts, frames.Named(held.Output.Frame), held.Output.Target.FileFormat.Extension), unit)))
               .As()
           select new QueueEntry<Unit>(entry.Queued, settings, entry.Folder, entry.Stem, entry.Overwrite, frames, outputs);

    internal static IO<QueueJob> Read(string path)
        => FilePublication.Read(path, s_stored, static stored => ArchivableDictionaries.Decoded(nameof(QueueJob), () => {
            toSeq((stored[nameof(Entries)] as JsonArray)?.OfType<JsonObject>())
                .Bind(static entry => toSeq((entry[nameof(Entry.Outputs)] as JsonArray)?.OfType<JsonObject>()))
                .Choose(static output => Optional(output[nameof(Output.Target)] as JsonObject))
                .Filter(static target => (string?)target[nameof(OutputTarget.Codec)] is "dwaa" or "dwab")
                .Iter(static target => target[nameof(OutputTarget.Codec)] = ExrCompression.Zip.Key);
            return stored.Deserialize(s_info);
        })).Bind(found => IO.lift(found.ToFin(Fault.Of(DarkroomReason.Missing, path))));
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
internal sealed partial class PackageFile {
    private static readonly JsonTypeInfo<JsonNode> s_node = ArchivableDictionaries.Info<JsonNode>();

    public static readonly PackageFile Copy = new(FileExtension.Create(".3dm"), None, static (doc, _, path, _) =>
        Exchange.WriteFile(doc, path, static options => (options.IncludeBitmapTable, options.IncludeRenderMeshes) = (true, true)).Map(unit));
    public static readonly PackageFile Job = new(FileExtension.Create(".json"), None, static (_, batch, path, copy) =>
        FilePublication.Write(path, QueueJob.Of(batch, copy), QueueJob.s_info));
    public static readonly PackageFile Schema = new(FileExtension.Create(".json"), Some(NamePart.Create(nameof(Schema))), static (_, _, path, _) =>
        FilePublication.Write(path, QueueJob.s_info.GetJsonSchemaAsNode(), s_node));

    public FileExtension Extension { get; }

    private readonly Option<NamePart> _part;

    [UseDelegateFromConstructor]
    public partial IO<Unit> Write(RhinoDoc doc, RenderBatch batch, OutputPath path, OutputPath copy);

    public OutputName Name(NamePart stamp) => new(Seq(stamp), new OutputVersioning.Unversioned(), _part.ToSeq(), None, Extension);
}
