using System.Buffers;
using System.Globalization;
using System.IO.Pipelines;
using System.Runtime.CompilerServices;
using MessagePack;
using Rasm.Data.Notices;

namespace Rasm.Data.Remote;

// --- [MODELS] --------------------------------------------------------------------------

[MessagePackObject(true)]
[UnionTag<RemoteFrame.Hello>(0), UnionTag<RemoteFrame.Welcome>(1), UnionTag<RemoteFrame.Run>(2), UnionTag<RemoteFrame.Ran>(3)]
[UnionTag<RemoteFrame.Open>(4), UnionTag<RemoteFrame.Chunk>(5), UnionTag<RemoteFrame.Noticed>(6), UnionTag<RemoteFrame.Closed>(7)]
internal closed record RemoteFrame {
    internal const int Version = 1;

    internal static MessagePackSerializerOptions Options { get; } = StoreCodec.MessagePackOptions().WithFraming();

    internal Fin<Welcome> Welcomed
        => this switch {
            Welcome welcome => welcome,
            Closed { Refusals: var refusals } => RemoteRefusal.Raised(refusals),
            Hello or Run or Ran or Open or Chunk or Noticed => Fault.Of(DataReason.Unreadable, GetType()),
        };

    internal Fin<Seq<RemoteReply>> Replies
        => this switch {
            Ran { Replies: var replies } => replies,
            Closed { Refusals: var refusals } => RemoteRefusal.Raised(refusals),
            Hello or Welcome or Run or Open or Chunk or Noticed => Fault.Of(DataReason.Unreadable, GetType()),
        };

    internal static async IAsyncEnumerable<RemoteFrame> Chunks(Stream content, [EnumeratorCancellation] CancellationToken token = default) {
        PipeReader reader = PipeReader.Create(content);
        try {
            for (ReadResult read = await reader.ReadAsync(token).ConfigureAwait(false); !read.IsCompleted || !read.Buffer.IsEmpty; read = await reader.ReadAsync(token).ConfigureAwait(false)) {
                yield return new Chunk(read.Buffer.ToArray());
                reader.AdvanceTo(read.Buffer.End);
            }
        } finally {
            await reader.CompleteAsync().ConfigureAwait(false);
        }
    }

    internal sealed record Hello(int Version) : RemoteFrame;

    internal sealed record Welcome(Seq<string> Hooks, Seq<string> Types, Seq<Scope> Scopes) : RemoteFrame;

    internal sealed record Run(Option<Scope> Scope, Seq<RemoteCall> Calls) : RemoteFrame;

    internal sealed record Ran(Seq<RemoteReply> Replies) : RemoteFrame;

    internal sealed record Open(RemoteCall Call) : RemoteFrame;

    internal sealed record Chunk(ReadOnlyMemory<byte> Bytes) : RemoteFrame;

    internal sealed record Noticed(ChangeNotice Notice) : RemoteFrame;

    internal sealed record Closed(Seq<RemoteRefusal> Refusals) : RemoteFrame;
}

[MessagePackObject(true)]
internal sealed record RemoteCall(string Hook, Option<string> Type, ReadOnlyMemory<byte> Arguments);

[MessagePackObject(true)]
internal sealed record RemoteRefusal(DataReason Reason, string Subject, Option<int> Index) {
    internal static Seq<RemoteRefusal> Of(Error error)
        => toSeq(error.AsIterable()).Map(static leaf => leaf.Filter<Fault<DataReason>>().Head is Fault<DataReason> fault
            ? fault.Reason
                .Map(reason => new RemoteRefusal(reason, string.Create(CultureInfo.InvariantCulture, $"{fault.Subject}"), fault.Index))
                .IfNone(() => new RemoteRefusal(DataReason.Unavailable, fault.Message, fault.Index))
            : new RemoteRefusal(DataReason.Unavailable, leaf.Message, None));

    internal static Error Raised(Seq<RemoteRefusal> refusals) => Error.Many(refusals.Map<Error>(static refusal => Fault.Of(refusal.Reason, refusal.Subject, refusal.Index)));
}

[MessagePackObject(true)]
[UnionTag<RemoteReply.Done>(0), UnionTag<RemoteReply.Refused>(1)]
internal closed record RemoteReply {
    internal sealed record Done(ReadOnlyMemory<byte> Value) : RemoteReply;

    internal sealed record Refused(Seq<RemoteRefusal> Refusals) : RemoteReply;
}
