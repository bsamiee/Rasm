using Rasm.Data.Records;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Server.Tests;

[Collection(typeof(PostgresCollection))]
public sealed class NoticeTests(PostgresCluster cluster) {
    [Fact(Timeout = 60_000)]
    public async Task AFilteredListenerSeesOnlyCommittedKeysAndPreservesMultilineMessages() {
        CancellationToken token = TestContext.Current.CancellationToken;
        var (_, address) = await cluster.DatabaseAsync(token);
        await using Store reader = await address.Open(PostgresCluster.Now).RunAsync(token);
        await using Store writer = await address.Open(PostgresCluster.Now).RunAsync(token);
        _ = await writer.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        Source<ChangeNotice> watch = await reader.Run(ChangeNotice.Watch("edits", "a/")).RunAsync(token);
        EncodedBytes json = new(CodecKind.Json, "{}"u8.ToArray());
        const string message = "saved\nnext page";
        IO<Option<long>> edits =
            from ignored in writer.Run(Document.Put("edits", "b/page", json))
            from changed in writer.Run(Op.Transaction(transaction =>
                from put in transaction.Run(Document.Put("edits", "a/page", json))
                from delete in transaction.Run(Document.Delete("edits", "a/page"))
                select delete))
            from completed in writer.Run(ChangeNotice.Publish("edits", message))
            select completed;

        Seq<ChangeNotice> notices = await watch.ReduceIO(Seq<ChangeNotice>(), (heard, notice) => notice.Kind switch {
            ChangeKind.Invalidated when heard.IsEmpty => writer.Run(ChangeNotice.Publish("edits", "ready")).Map(_ => Reduced.Continue(heard)),
            ChangeKind.Channel when notice.Data == Some("ready") => heard.IsEmpty
                ? edits.Map(_ => Reduced.Continue(heard.Add(notice)))
                : IO.pure(Reduced.Continue(heard)),
            ChangeKind.Channel => IO.pure(Reduced.Done(heard.Add(notice))),
            _ => IO.pure(Reduced.Continue(heard.Add(notice))),
        }).RunAsync(token);

        Assert.Equal([(ChangeKind.Upserted, "a/page"), (ChangeKind.Deleted, "a/page"), (ChangeKind.Channel, "")],
            notices.Skip(1).Select(static notice => (notice.Kind, notice.Key)));
        Assert.Equal(Some(message), notices.Last.Bind(static notice => notice.Data));
    }

    [Fact(Timeout = 60_000)]
    public async Task AFailedConsumerGetsTheUnacknowledgedTransactionAgainButNeverTheRollback() {
        CancellationToken token = TestContext.Current.CancellationToken;
        var (_, address) = await cluster.DatabaseAsync(token);
        await using Store writer = await address.Open(PostgresCluster.Now).RunAsync(token);
        _ = await writer.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        EncodedBytes json = new(CodecKind.Json, "{}"u8.ToArray());
        Op<Source<ChangeNotice>> follow = ChangeNotice.Follow($"reader_{Guid.NewGuid():N}", ["edits"]);
        Error interruption = Error.New("consumer failed before acknowledgement");
        await using (Store reader = await address.Open(PostgresCluster.Now).RunAsync(token)) {
            Source<ChangeNotice> feed = await reader.Run(follow).RunAsync(token);
            IO<Unit> publish = IO.liftAsync(async env => {
                await Expect.FailReasonAsync(writer.Run(Op.Transaction(transaction =>
                    from staged in transaction.Run(Document.Put("edits", "discarded", json))
                    from missing in transaction.Run(Document.Delete("edits", "missing", Some<Precondition>(new Precondition.Exists())))
                    select missing)), DataReason.NotFound);
                _ = await writer.Run(Op.Transaction(transaction =>
                    from first in transaction.Run(Document.Put("edits", "first", json))
                    from second in transaction.Run(Document.Put("edits", "second", json))
                    select second)).RunAsync(env.Token);
                return unit;
            });

            Error failure = await feed.ReduceIO(unit, (_, notice) => notice.Kind is ChangeKind.Invalidated
                ? publish.Map(static _ => Reduced.Unit)
                : IO.lift(() => Assert.Equal("first", notice.Key)).Bind(_ => IO.fail<Unit>(interruption)).Map(static _ => Reduced.Unit)).RequireFailureAsync();
            Assert.True(failure.Is(interruption));
        }

        _ = await writer.Run(Document.Put("edits", "later", json)).RunAsync(token);
        await using Store resumed = await address.Open(PostgresCluster.Now).RunAsync(token);
        Source<ChangeNotice> replay = await resumed.Run(follow).RunAsync(token);
        var keys = await replay.ReduceIO(Seq<string>(), static (seen, notice) => IO.pure(notice.Key == "later"
            ? Reduced.Done(seen.Add(notice.Key))
            : Reduced.Continue(seen.Add(notice.Key)))).RunAsync(token);
        Assert.Equal(["first", "second", "later"], keys.ToArray());
    }
}
