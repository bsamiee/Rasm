using Taraz.CSharp.State;
using Xunit;

namespace Taraz.Tests.CSharp.State;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RetriedEffectTests : CSharpRuleTest<RetriedEffectRule> {
    [Fact]
    public Task OnlyTheResourceThatEscapesTheRetriedFactoryCanLeakOnAConflict()
        => VerifyFilesAsync([
            ("/Cache.cs", """
            using System.Collections.Concurrent;
            using System.IO;

            internal static class Cache {
                internal static Stream Open(ConcurrentDictionary<string, Stream> entries, string key)
                    => entries.GetOrAdd(key, {|TNET0305:static _ => Factories.Open()|});

                internal static long Read(ConcurrentDictionary<string, long> entries, string key)
                    => entries.GetOrAdd(key, static _ => Factories.Size());
            }
            """),
            ("/Factories.cs", """
            using System.IO;

            internal static class Factories {
                internal static Stream Open() => Build();
                private static Stream Build() => new MemoryStream();

                internal static long Size() {
                    using MemoryStream stream = new();
                    return stream.Length;
                }
            }
            """),
        ]);

    [Fact]
    public Task FollowsStoredFactoriesAndDistinguishesSharedAliasesFromLocalParseResults()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Collections.Concurrent;
        using System.Collections.Generic;

        internal static class Cache {
            private static readonly List<int> Journal = [];

            internal static int Parsed(ConcurrentDictionary<string, int> entries, string key) {
                Func<string, int> parse = static text => {
                    int.TryParse(text, out int parsed);
                    return parsed;
                };
                return entries.GetOrAdd(key, parse);
            }

            internal static int Recorded(ConcurrentDictionary<int, int> entries, int key) {
                Func<int, int> write = static value => {
                    List<int> alias = Journal;
                    alias.Add(value);
                    return value;
                };
                return entries.GetOrAdd(key, {|#0:write|});
            }
        }
        """,
            Diagnostic("TNET0305").WithLocation(0).WithArguments("ConcurrentDictionary.GetOrAdd", "alias.Add(value);"));

    [Fact]
    public Task FillingACacheWithARepeatableValueIsNoEffect()
        => VerifyAnalyzerAsync(
            """
        using System.Collections.Concurrent;
        using System.IO;

        internal sealed class Entry(string name) {
            private static readonly ConcurrentDictionary<string, int> Lengths = new();
            private string? _label;
            private Stream? _stream;

            internal string Label => _label ??= name.Trim();

            internal Stream Content => _stream ??= File.OpenRead(name);

            internal static string Labeled(ConcurrentDictionary<int, string> entries, int key, Entry entry)
                => entries.GetOrAdd(key, _ => entry.Label);

            internal static int Counted(ConcurrentDictionary<int, int> entries, int key, string text) =>
                entries.GetOrAdd(key, _ => {
                    Lengths.TryAdd(text, text.Length);
                    return text.Length;
                });

            internal static Stream Opened(ConcurrentDictionary<int, Stream> entries, int key, Entry entry)
                => entries.GetOrAdd(key, {|TNET0305:_ => entry.Content|});
        }
        """);

    [Fact]
    public Task SeparatesFactoryLocalDeconstructionFromWritesOutsideTheFactory()
        => VerifyAnalyzerAsync(
            """
        using System.Collections.Concurrent;
        using System.Linq;

        internal static class Cached {
            private static int observed;

            internal static string Formatted(ConcurrentDictionary<int, string> entries, int key) =>
                entries.GetOrAdd(key, static value => string.Create(System.Globalization.CultureInfo.InvariantCulture, $"order:{value}"));

            internal static int Named(ConcurrentDictionary<int, int> entries, int key) =>
                entries.GetOrAdd(key, static value => (from step in Enumerable.Range(0, value) let doubled = step * 2 select doubled).Sum());

            internal static int Local(ConcurrentDictionary<int, int> entries, int key) =>
                entries.GetOrAdd(key, static value => {
                    (int quotient, int remainder) = int.DivRem(value, 3);
                    return quotient + remainder;
                });

            internal static int Shared(ConcurrentDictionary<int, int> entries, int key) =>
                entries.GetOrAdd(key, {|TNET0305:static value => {
                    int remainder;
                    (observed, remainder) = int.DivRem(value, 3);
                    return observed + remainder;
                }|});
        }
        """);

    [Fact]
    public Task SeparatesLocalArraysAndOutArgumentsFromSharedOnes()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Collections.Concurrent;

        internal static class Orders {
            private static readonly string[] s_shared = ["b", "a"];
            private static int s_rest;

            private static int Split(int value, out int rest) {
                rest = value % 3;
                return value / 3;
            }

            private static void Check(string key) {
                if (key.Length is 0) {
                    throw new ArgumentException("empty", nameof(key));
                }
            }

            internal static int Local(ConcurrentDictionary<int, int> entries, int key) =>
                entries.GetOrAdd(key, static value => Split(value, out int rest) + rest);

            internal static int Leaked(ConcurrentDictionary<int, int> entries, int key) =>
                entries.GetOrAdd(key, {|TNET0305:static value => Split(value, out s_rest)|});

            internal static string[] Sorted(ConcurrentDictionary<string, string[]> entries, string key) =>
                entries.GetOrAdd(key, static text => {
                    Check(text);
                    string[] parts = text.Split('|');
                    Array.Sort(parts);
                    return parts;
                });

            internal static string[] Reordered(ConcurrentDictionary<string, string[]> entries, string key) =>
                entries.GetOrAdd(key, {|TNET0305:static _ => {
                    Array.Sort(s_shared);
                    return s_shared;
                }|});
        }
        """);

    [Fact]
    public Task SeparatesDeferredFactoriesAndConstructedMembersFromRepeatedEffects()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Collections.Concurrent;
        using System.IO;
        using System.Threading;

        internal sealed class Entry {
            internal Entry(string key) {
                Key = key;
            }

            internal string Key { get; }
        }

        internal sealed class Counted {
            private static int s_made;

            internal Counted(string key) {
                Key = key;
                s_made++;
            }

            internal string Key { get; }
        }

        internal sealed record Named {
            internal string Key { get; init => field = value.Trim(); } = "";
        }

        internal static class Files {
            internal static Lazy<Stream> Deferred(ConcurrentDictionary<string, Lazy<Stream>> entries, string key) =>
                entries.GetOrAdd(key, static path => new Lazy<Stream>(() => File.OpenRead(path)));

            internal static Lazy<Stream> Published(string path) =>
                new Lazy<Stream>({|TNET0305:() => File.OpenRead(path)|}, LazyThreadSafetyMode.PublicationOnly);

            internal static Entry Constructed(ConcurrentDictionary<string, Entry> entries, string key) =>
                entries.GetOrAdd(key, static text => new Entry(text));

            internal static Named Normalized(ConcurrentDictionary<string, Named> entries, string key) =>
                entries.GetOrAdd(key, static text => new Named { Key = text });

            internal static Counted Shared(ConcurrentDictionary<string, Counted> entries, string key) =>
                entries.GetOrAdd(key, {|TNET0305:static text => new Counted(text)|});
        }
        """);

    [Fact]
    public Task OnlyTheWinningAsyncFactoryRunsWhenTheCacheEntryIsReadAfterInsertion()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Collections.Concurrent;
        using System.IO;
        using System.Threading;
        using System.Threading.Tasks;
        using Microsoft.VisualStudio.Threading;

        internal static class Cache {
            private static Task<MemoryStream> Open(CancellationToken token) => Task.Run(static () => new MemoryStream(), token);

            internal static Task<MemoryStream> Winner(ConcurrentDictionary<int, AsyncLazy<MemoryStream>> entries, int key, CancellationToken token) =>
                entries.GetOrAdd(key, static (_, cancel) => new AsyncLazy<MemoryStream>(() => Open(cancel), joinableTaskFactory: null), token).GetValueAsync(token);

            internal static Task<MemoryStream> Started(ConcurrentDictionary<int, Task<MemoryStream>> entries, int key) =>
                entries.GetOrAdd(key, {|TNET0305:static _ => new AsyncLazy<MemoryStream>(() => Open(default), null).GetValueAsync()|});

            internal static MemoryStream Read(ConcurrentDictionary<int, MemoryStream> entries, int key) =>
                entries.GetOrAdd(key, {|TNET0305:static _ => {
                    AsyncLazy<MemoryStream> entry = new(() => Open(default), null);
                    return entry.GetValue();
                }|});

            internal static Other.AsyncLazy<MemoryStream> Eager(ConcurrentDictionary<int, Other.AsyncLazy<MemoryStream>> entries, int key) =>
                entries.GetOrAdd(key, {|TNET0305:static _ => new Other.AsyncLazy<MemoryStream>(() => Open(default))|});
        }

        namespace Other {
            internal sealed class AsyncLazy<T>(Func<Task<T>> factory) {
                internal Task<T> Value { get; } = factory();
            }
        }
        """);

    [Fact]
    public Task AConstructorFillingTheCollectionItsOwnInitializerCreatesRepeatsNothingShared()
        => VerifyAnalyzerAsync(
            """
        using System.Collections.Concurrent;
        using System.Collections.Generic;

        internal sealed class Table {
            private readonly Dictionary<int, int> _bits = [];
            private readonly List<int> _order = new();

            internal Table(int key, int value) {
                _bits[key] = value;
                _order.Add(key);
            }
        }

        internal sealed class Shared {
            private readonly Dictionary<int, int> _bits;

            internal Shared(Dictionary<int, int> bits, int key, int value) {
                _bits = bits;
                _bits[key] = value;
            }
        }

        internal static class Tables {
            internal static Table Owned(ConcurrentDictionary<int, Table> entries, int key) =>
                entries.GetOrAdd(key, static value => new Table(value, value));

            internal static Shared Filled(ConcurrentDictionary<int, Shared> entries, Dictionary<int, int> bits, int key) =>
                entries.GetOrAdd(key, {|TNET0305:value => new Shared(bits, value, value)|});
        }
        """);

    [Fact]
    public Task BothAddAndUpdateCanRunMoreThanOnceBeforePublication()
        => VerifyAnalyzerAsync(
            """
            using System.Collections.Concurrent;
            using System.Threading;

            internal static class Ledger {
                private static int _attempts;

                internal static int Post(ConcurrentDictionary<int, int> accounts, int key) =>
                    accounts.AddOrUpdate(key, {|TNET0305:static _ => Interlocked.Increment(ref _attempts)|},
                        {|TNET0305:static (_, balance) => balance + Interlocked.Increment(ref _attempts)|});

                internal static int Credit(ConcurrentDictionary<int, int> accounts, int key, int amount) =>
                    accounts.AddOrUpdate(key, static (_, delta) => delta, static (_, balance, delta) => balance + delta, amount);
            }
            """);

    [Fact]
    public Task AFactoryCanReachAnAsyncResourceThroughAnInterfaceImplementation()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Collections.Concurrent;
        using System.Threading.Tasks;

        internal sealed class Lease : IAsyncDisposable {
            public ValueTask DisposeAsync() => ValueTask.CompletedTask;
        }

        internal interface IStore {
            IAsyncDisposable Open();
        }

        internal sealed class Store : IStore {
            IAsyncDisposable IStore.Open() => new Lease();
        }

        internal static class Cache {
            internal static IAsyncDisposable Rent(ConcurrentDictionary<int, IAsyncDisposable> entries, int key) {
                IStore store = new Store();
                return entries.GetOrAdd(key, {|TNET0305:_ => store.Open()|});
            }

            internal static IAsyncDisposable Shared(ConcurrentDictionary<int, IAsyncDisposable> entries, int key, Lease lease) =>
                entries.GetOrAdd(key, _ => lease);
        }
        """);
}
