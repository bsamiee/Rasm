using Darkroom.Output;
using Darkroom.Queue.Frames;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rhino;

namespace Darkroom.Queue.Planning;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ViewSet(Seq<QueuedRender> Entries, OutputCapture Output) {
    public Option<FilePath> Document { get; init; }
    public Option<LocalDate> Date { get; init; }
    public HashMap<Guid, EncodedBytes> Grades { get; init; }
    public HashMap<Guid, HashSet<SequenceNumber>> Saved { get; init; }
    public bool Delivers { get; init; }

    internal bool HasSidecars => Delivers && (Output.ExportLut || Output.ExportStMap);

    public static IO<ViewSet> Of(RhinoDoc doc, ViewList queue)
        => IO.lift(() => new ViewSet(queue.Entries.Filter(static entry => entry.Active).Strict(), queue.Output) {
            Document = Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption()),
            Date = Some(DarkroomPlugIn.Today),
            Delivers = queue.Target is QueueTarget.JobFile,
        }).OnMainThread;
}

internal sealed record ViewWork(Guid Run, QueuedRender Entry, EncodedBytes Grade, OutputCapture Output) {
    private static readonly StoreCodec<EffectChain> s_effects = EffectCatalog.Standard.Info;
    private static readonly StoreCodec<ViewWork> s_codec = DictionaryCodec.Info<ViewWork>();
    private static readonly StoreCodec<DocumentStamp> s_stamp = DictionaryCodec.Info<DocumentStamp>();

    public Option<FilePath> Document { get; init; }
    public Option<LocalDate> Date { get; init; }
    public bool Delivers { get; init; }

    internal ViewSet Alone => new([Entry], Output) {
        Document = Document, Date = Date, Delivers = Delivers, Grades = HashMap((Entry.Id, Grade)),
    };

    internal Fin<string> Key(DocumentStamp stamp)
        => from work in s_codec.Encode(this with { Run = Guid.Empty, Entry = Entry.RenderIdentity(), Date = None })
           from model in s_stamp.Encode(stamp)
           select ContentKeys.Of(nameof(ViewWork), hash => {
               ContentKeys.Bytes(hash, work.Bytes.Span);
               return ContentKeys.Bytes(hash, model.Bytes.Span);
           }).Id.ToString("N");

    internal static Fin<EncodedBytes> Encoded(EffectChain grade) => s_effects.Encode(grade);

    internal static Fin<EffectChain> Decoded(EncodedBytes grade) => s_effects.Decode(grade);
}

internal sealed record ViewFrames(HashMap<int, KeptGeneration> Frames) {
    internal ViewFrames With(KeptGeneration frame) => new(Frames.AddOrUpdate(frame.Moment.To(), frame));
}
