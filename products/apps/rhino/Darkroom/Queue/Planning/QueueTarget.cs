using Darkroom.Output;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.Storage.Files;

namespace Darkroom.Queue.Planning;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record QueueTarget {
    private static readonly NamePart s_jobs = NamePart.Create("jobs");

    internal sealed record Here : QueueTarget;

    internal sealed record JobFile(OutputFolder Folder) : QueueTarget;

    internal sealed record OtherRhino : QueueTarget {
        public bool Quits { get; init; }
    }

    private static Fin<OutputFolder> Jobs(OutputFolder folder)
        => folder switch {
            OutputFolder.Absolute { Folder: var held } => FolderPath.From(Path.Join(held.To(), s_jobs.To())).Map<OutputFolder>(static jobs => new OutputFolder.Absolute(jobs)),
            OutputFolder.BesideDocument { Segments: var segments } => new OutputFolder.BesideDocument(segments.Add(s_jobs)),
        };

    public static Seq<QueueTarget> All(OutputCapture output)
        => [new Here(), new OtherRhino(), new OtherRhino { Quits = true }, .. Jobs(output.Folder).Map<QueueTarget>(static folder => new JobFile(folder)).ToSeq()];
}
