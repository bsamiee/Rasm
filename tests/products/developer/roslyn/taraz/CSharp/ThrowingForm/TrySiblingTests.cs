using Taraz.CSharp;
using Taraz.CSharp.ControlFlow;
using Xunit;

namespace Taraz.Tests.CSharp.ThrowingForm;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TrySiblingTests : CSharpRuleTest<TrySiblingRule> {
    [Fact]
    public Task AWrapperCanThrowOnAnotherTypesTryParseFailureWithoutDeclaringItsOwnTryMethod()
        => new CSharpCodeFixTest<TrySiblingRule, CSharpCodeFix> {
            TestState = { Sources = {
                ("/Reading.cs", """
                internal static class Reading {
                    internal static int Count(string text) => {|#0:Numbers.Count(text)|};
                    internal static int OrZero(string text) => Numbers.OrZero(text);
                }
                """),
                ("/Numbers.cs", """
                using System;

                internal static class Numbers {
                    internal static int Count(string text) => int.TryParse(text, out int count) ? count : throw new FormatException(text);
                    internal static int OrZero(string text) => int.TryParse(text, out int count) ? count : 0;
                }
                """),
            }, },
            ExpectedDiagnostics = {
                Diagnostic("TNET0112").WithLocation(0).WithArguments("Numbers.Count(text)", nameof(int.TryParse)),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task AWrapperInAnotherFileOnlyNeedsTheTryFormWhenItThrows()
        => new CSharpCodeFixTest<TrySiblingRule, CSharpCodeFix> {
            TestState = { Sources = {
                ("/Caller.cs", """
                internal static class Caller {
                    internal static int Read(string value) => {|#0:Lookup.Read(value)|};
                    internal static int Defaulted(string value) => Lookup.Defaulted(value);
                }
                """),
                ("/Lookup.cs", """
                using System;

                internal static class Lookup {
                    internal static int Read(string value) => TryRead(value, out int found) ? found : throw new ArgumentException();
                    internal static bool TryRead(string value, out int found) => (found = value.Length) > 0;
                    internal static int Defaulted(string value) => TryDefaulted(value, out int found) ? found : -1;
                    internal static bool TryDefaulted(string value, out int found) => (found = value.Length) > 0;
                }
                """),
            }, },
            ExpectedDiagnostics = {
                Diagnostic("TNET0112").WithLocation(0).WithArguments("Lookup.Read(value)", "TryRead"),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task ReportsMembersThatThrowOnRejectionAndKeepsUnrelatedOrInaccessibleSiblings()
        => VerifyAnalyzerAsync(
            """
            using Catalog;

            internal static class Called {
                internal static int Found(Catalog.Registry registry, string name) => {|#0:registry.Find(name)|};
                internal static int Parsed(string text) => {|#1:Catalog.Registry.Parse(text)|};
                internal static T Chosen<T>(Catalog.Registry registry, string name) where T : struct => {|#2:registry.Pick<T>(name)|};
                internal static int Located(Catalog.Registry registry, string name) => {|#3:registry.Locate(name)|};
                internal static long Counted(Catalog.Registry registry, string name) => registry.Count(name);
                internal static void Dropped(Catalog.Registry registry, string name) => registry.Remove(name);
                internal static int Sized(Catalog.Registry registry, string name) => registry.Size(name);
                internal static int Ranked(Catalog.Registry registry, string name) => registry.Rank(name);
                internal static int Slotted(Catalog.Registry registry, string name) => registry.Slot(name);
                internal static int Weighed(Catalog.Registry registry, string name) => registry.Weigh(name);
                internal static int Calculated(Catalog.Registry registry, string name) => registry.Calculate(name);
                internal static int Classified(Catalog.Registry registry, string name) => registry.Classify(name);
                internal static int Known(Catalog.Registry registry) => registry.Find("unit");
            }

            namespace Catalog {
                internal static class Lookups {
                    internal static int Locate(this Registry registry, string name) =>
                        TryLocate(registry, name, out var location) ? location : throw new System.ArgumentException();
                    internal static bool TryLocate(this Registry registry, string name, out int located) => (located = name.Length) > 0;
                }

                internal sealed class Registry {
                    internal int Find(string name) => TryFind(name, out var found) ? found : throw new System.ArgumentException();
                    internal bool TryFind(string name, out int found) => (found = name.Length) > 0;
                    internal static int Parse(string text) => TryParse(text, out var parsed) ? parsed : throw new System.FormatException();
                    internal static bool TryParse(string text, out int value) => (value = text.Length) > 0;
                    internal T Pick<T>(string name) where T : struct =>
                        TryPick<T>(name, out var picked) ? picked : throw new System.ArgumentException();
                    internal bool TryPick<T>(string name, out T picked) where T : struct {
                        picked = default;
                        return name.Length > 0;
                    }
                    internal long Count(string name) => TryCount(name, out int count) ? count : throw new System.ArgumentException();
                    internal bool TryCount(string name, out int counted) => (counted = name.Length) > 0;
                    internal void Remove(string name) => _ = name;
                    internal bool TryRemove(string name, out bool removed) => removed = name.Length > 0;
                    internal int Size(string name) => TrySize(name, out int size) ? size : throw new System.ArgumentException();
                    internal static bool TrySize(string name, out int size) => (size = name.Length) > 0;
                    internal int Rank(string name) => name.Length;
                    internal int TryRank(string name, out int rank) => rank = name.Length;
                    internal int Slot(string name) => name.Length;
                    internal bool TrySlot(string name, ref int slot) => (slot = name.Length) > 0;
                    internal int Weigh(string name) => TryWeigh(name, out int weight) ? weight : throw new System.ArgumentException();
                    internal bool TryWeigh(object name, out int weight) => (weight = name.GetHashCode()) > 0;
                    internal int Calculate(string name) => name.Length;
                    internal bool TryCalculate(string name, out int count) => (count = name.Length) > 0;
                    internal int Classify(string name) => TryClassify(name, out var count) ? count : throw new System.ArgumentException();
                    private bool TryClassify(string name, out int count) => (count = name.Length) > 0;
                }
            }
            """,
            Diagnostic("TNET0111").WithLocation(0).WithArguments("registry.Find(name)", "TryFind"),
            Diagnostic("TNET0111").WithLocation(1).WithArguments("Catalog.Registry.Parse(text)", nameof(int.TryParse)),
            Diagnostic("TNET0111").WithLocation(2).WithArguments("registry.Pick<T>(name)", "TryPick"),
            Diagnostic("TNET0111").WithLocation(3).WithArguments("registry.Locate(name)", "TryLocate"));

    [Fact]
    public Task ReportsReadsOfCallerSuppliedMapsAndKeepsDerivedTablesAndExactGuards()
        => VerifyAnalyzerAsync(
            """
            using System.Collections.Generic;
            using System.Linq;

            internal static class Indexed {
                internal static int Unlisted(Dictionary<string, int> entries) => {|#1:entries["unit"]|};
                internal static void Stored(IDictionary<string, int> entries, int value) => entries["unit"] = value;
                internal static int Unrelated(IDictionary<string, int> entries, IDictionary<string, int> other, string key) =>
                    other.ContainsKey(key) ? {|#2:entries[key]|} : -1;
                internal static int Guarded(IDictionary<string, int> entries, string key) => entries.ContainsKey(key) ? entries[key] : -1;
                internal static int RemovedNow(Dictionary<string, int> entries, string key) =>
                    entries.Remove(key) ? {|TNET0111:entries[key]|} : -1;

                internal static int Present(Dictionary<string, int> entries, string key) =>
                    entries.TryGetValue(key, out _) ? entries[key] : -1;

                internal static int GuardClause(IDictionary<string, int> entries, string key) {
                    if (!entries.ContainsKey(key)) return -1;
                    return entries[key];
                }
                internal static int ChangedKey(IDictionary<string, int> entries, string key, string next) {
                    if (!entries.ContainsKey(key)) return -1;
                    key = next;
                    return {|#5:entries[key]|};
                }
                internal static int Removed(Dictionary<string, int> entries, string key) {
                    if (!entries.ContainsKey(key)) return -1;
                    entries.Remove(key);
                    return {|#6:entries[key]|};
                }

                internal static int Built(string[] names) {
                    var table = names.ToDictionary(name => name, name => name.Length);
                    return names.Sum(name => table[name]);
                }
                internal static int AlternateAlias(Dictionary<string, int> entries, string key) {
                    var map = entries;
                    return {|#3:map[key]|};
                }
                internal static IEnumerable<int> OwnKeys(IReadOnlyDictionary<string, int> entries) => entries.Keys.Select(key => entries[key]);
                internal static IEnumerable<int> ForeignKeys(IReadOnlyDictionary<string, int> entries, IReadOnlyDictionary<string, int> other) =>
                    other.Keys.Select(key => {|#4:entries[key]|});
            }
            """,
            Diagnostic("TNET0111").WithLocation(1).WithArguments("""entries["unit"]""", nameof(System.Collections.Generic.Dictionary<,>.TryGetValue)),
            Diagnostic("TNET0111").WithLocation(2).WithArguments("entries[key]", nameof(System.Collections.Generic.Dictionary<,>.TryGetValue)),
            Diagnostic("TNET0111").WithLocation(3).WithArguments("map[key]", nameof(System.Collections.Generic.Dictionary<,>.TryGetValue)),
            Diagnostic("TNET0111").WithLocation(4).WithArguments("entries[key]", nameof(System.Collections.Generic.Dictionary<,>.TryGetValue)),
            Diagnostic("TNET0111").WithLocation(5).WithArguments("entries[key]", nameof(System.Collections.Generic.Dictionary<,>.TryGetValue)),
            Diagnostic("TNET0111").WithLocation(6).WithArguments("entries[key]", nameof(System.Collections.Generic.Dictionary<,>.TryGetValue)));

    [Fact]
    public Task ChecksLiteralByteWidthAndTheLengthGuardOfTheSpanActuallyRead()
        => VerifyAnalyzerAsync(
            """
            using System;
            using System.Buffers.Binary;

            internal static class Format {
                internal static uint Header => BinaryPrimitives.ReadUInt32BigEndian("éé"u8);
                internal static uint Short => {|#0:BinaryPrimitives.ReadUInt32BigEndian("é"u8)|};
                internal static uint Read(ReadOnlySpan<byte> source) => {|#1:BinaryPrimitives.ReadUInt32BigEndian(source)|};
                internal static uint Guarded(ReadOnlySpan<byte> source) => source.Length >= sizeof(uint) ? BinaryPrimitives.ReadUInt32BigEndian(source) : 0u;
                internal static uint ReversedWidth(ReadOnlySpan<byte> source) =>
                    sizeof(uint) <= source.Length ? BinaryPrimitives.ReadUInt32BigEndian(source) : 0u;
                internal static uint Other(ReadOnlySpan<byte> source, ReadOnlySpan<byte> guard) =>
                    guard.Length >= sizeof(uint) ? {|#2:BinaryPrimitives.ReadUInt32BigEndian(source)|} : 0u;
                internal static uint Reassigned(ReadOnlySpan<byte> source, ReadOnlySpan<byte> other) {
                    if (source.Length < sizeof(uint)) return 0u;
                    source = other;
                    return {|#3:BinaryPrimitives.ReadUInt32BigEndian(source)|};
                }
                internal static int Number(string text) => {|#4:int.Parse(text)|};
                internal static int Named(string text) =>
                    {|#5:int.Parse(provider: System.Globalization.CultureInfo.InvariantCulture, s: text)|};
                internal static int FixedNumber => int.Parse("123");
            }
            """,
            Diagnostic("TNET0111").WithLocation(0)
                .WithArguments("""BinaryPrimitives.ReadUInt32BigEndian("é"u8)""", nameof(System.Buffers.Binary.BinaryPrimitives.TryReadUInt32BigEndian)),
            Diagnostic("TNET0111").WithLocation(1)
                .WithArguments("BinaryPrimitives.ReadUInt32BigEndian(source)", nameof(System.Buffers.Binary.BinaryPrimitives.TryReadUInt32BigEndian)),
            Diagnostic("TNET0111").WithLocation(2)
                .WithArguments("BinaryPrimitives.ReadUInt32BigEndian(source)", nameof(System.Buffers.Binary.BinaryPrimitives.TryReadUInt32BigEndian)),
            Diagnostic("TNET0111").WithLocation(3)
                .WithArguments("BinaryPrimitives.ReadUInt32BigEndian(source)", nameof(System.Buffers.Binary.BinaryPrimitives.TryReadUInt32BigEndian)),
            Diagnostic("TNET0111").WithLocation(4).WithArguments("int.Parse(text)", nameof(int.TryParse)),
            Diagnostic("TNET0111").WithLocation(5).WithArguments("int.Parse(provider: System.Globalization.CultureInfo.InvariantCulture, s: text)", nameof(int.TryParse)));

    [Fact]
    public Task EveryCallerOfTheEarlyReturnWrapperMustBeAbleToForwardTheSameInputs()
        => new CSharpCodeFixTest<TrySiblingRule, CSharpCodeFix> {
            TestState = { Sources = {
                ("/Reader.cs", """
            internal static class Reader {
                internal static int Take(string text) {
                    if (TryTake(text, out int value)) return value;
                    throw new System.FormatException();
                }

                internal static bool TryTake(string text, out int value) => int.TryParse(text, out value);

                internal static int First(string text, string fallback) {
                    if (TryFirst(fallback, text, out int value)) return value;
                    throw new System.FormatException();
                }

                internal static bool TryFirst(string text, string fallback, out int value) =>
                    int.TryParse(text, out value) || int.TryParse(fallback, out value);
            }
            """),
                ("/Orders.cs", """
            internal static class Orders {
                internal static int Quantity(string text) => {|TNET0112:Reader.Take(text)|};
                internal static int Chosen(string text, string fallback) => Reader.First(text, fallback);
            }
            """),
                ("/Inventory.cs", """
            internal static class Inventory {
                internal static int Remaining(string text) => {|TNET0112:Reader.Take(text)|} - 1;
            }
            """),
            }, },
        }.RunAsync(TestContext.Current.CancellationToken);
}
