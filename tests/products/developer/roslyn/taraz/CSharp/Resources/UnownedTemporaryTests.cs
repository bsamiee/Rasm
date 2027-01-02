using Taraz.CSharp.Resources;
using Xunit;

namespace Taraz.Tests.CSharp.Resources;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UnownedTemporaryTests : CSharpRuleTest<UnownedTemporaryRule> {
    [Fact]
    public Task AReceiverNeedsAnOwnerUntilTheReadFinishes()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.IO;
        using System.Text;
        using System.Threading.Tasks;

        internal static class Files {
            internal static Func<string> Text(string path) => () => {|TNET0405:new StreamReader(path)|}.ReadToEnd();
            internal static Func<long> Length(string path) => () => {|TNET0405:new FileStream(path, FileMode.Open)|}.Length;

            internal static Func<string> Held(string path) => () => {
                using StreamReader reader = new(path);
                return reader.ReadToEnd();
            };

            internal static Func<byte[]> Copied(byte[] bytes) => () => new MemoryStream(bytes).ToArray();
            internal static Func<string> Joined() => () => new StringWriter(new StringBuilder()).ToString();
            internal static Func<Task<string>> Leaked(string path) => () => {|TNET0405:new StreamReader(path)|}.ReadToEndAsync();
            internal static Func<Task<string>> Complete(string path) => async () => {
                using StreamReader reader = new(path);
                return await reader.ReadToEndAsync();
            };
            internal static Action<string> Release() => path => new StreamReader(path).Dispose();
            internal static Func<StreamReader> Opened(string path) => () => new StreamReader(path);
        }
        """);

    [Fact]
    public Task ARefusedChildAndAClonedChannelStayOwnedByTheCaller()
        => VerifySourceAsync("""
            using Rhino.Render;

            internal static class Resources {
                internal static void Assign(RenderContent parent, RenderContent source, RenderWindow.Channel channel) {
                    parent.SetChild({|TNET0405:source.MakeCopy()|}, "diffuse");
                    var child = source.MakeCopy();
                    if (!parent.SetChild(child, "opacity")) child.Dispose();
                    _ = {|TNET0405:channel.Clone()|}.PixelSize();
                    _ = {|TNET0405:channel.Clone()|};
                    using var copy = channel.Clone();
                    _ = copy.PixelSize();
                }
            }
            """);

    [Fact]
    public Task CancellationCanRejectAPreviouslyAcquiredLease()
        => VerifySourceAsync("""
            using BitFaster.Caching;
            using System;
            using System.IO;
            using System.Threading.Tasks;

            internal static class Leases {
                internal static async Task Publish(IScopedAsyncCache<int, Stream> cache, Func<int, Task<Scoped<Stream>>> create,
                    TaskCompletionSource<Lifetime<Stream>> promise, Lifetime<Stream> existing) {
                    var abandoned = await {|TNET0405:cache.ScopedGetOrAddAsync(1, create)|}.ConfigureAwait(false);
                    promise.TrySetResult(abandoned);
                    var offered = await cache.ScopedGetOrAddAsync(2, create);
                    if (!promise.TrySetResult(offered)) offered.Dispose();
                    promise.TrySetResult(existing);
                    promise.TrySetResult(await {|TNET0405:cache.ScopedGetOrAddAsync(3, create)|}.AsTask());
                }

                internal static async Task<Task<Lifetime<Stream>>> Private(IScopedAsyncCache<int, Stream> cache, Func<int, Task<Scoped<Stream>>> create) {
                    var promise = new TaskCompletionSource<Lifetime<Stream>>();
                    promise.TrySetResult(await cache.ScopedGetOrAddAsync(1, create));
                    return promise.Task;
                }
            }
            """);
}
