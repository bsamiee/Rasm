using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Members;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TrySiblingTests : CSharpAnalyzerVerifier<TrySiblingRule> {
    [Fact]
    public Task ReportsRejectionFromAWrapperDeclaredInAnotherFile()
        => VerifyAsync(new() {
            TestState = { Sources = {
                ("/Caller.cs", """
                internal static class Caller {
                    internal static int Read(string value) => {|#0:Lookup.Read(value)|};
                }
                """),
                ("/Lookup.cs", """
                using System;

                internal static class Lookup {
                    internal static int Read(string value) => TryRead(value, out int found) ? found : throw new ArgumentException();
                    internal static bool TryRead(string value, out int found) => (found = value.Length) > 0;
                }
                """),
            }, },
        }, Diagnostic("TRZ3111").WithLocation(0).WithArguments("Lookup.Read(value)", "TryRead"));

    [Fact]
    public Task ReportsMembersThatThrowOnRejectionAndKeepsUnrelatedOrInaccessibleSiblings()
        => new CSharpAnalyzerTest<TrySiblingRule> {
            TestCode = """
                using Catalog;

                internal static class Called {
                    internal static int Found(Catalog.Registry registry, string name) => {|#0:registry.Find(name)|};
                    internal static int Parsed(string text) => {|#1:Catalog.Registry.Parse(text)|};
                    internal static T Chosen<T>(Catalog.Registry registry, string name) where T : struct => {|#2:registry.Pick<T>(name)|};
                    internal static int Located(Catalog.Registry registry, string name) => {|#3:registry.Locate(name)|};
                    internal static long Counted(Catalog.Registry registry) => registry.Count("unit");
                    internal static void Dropped(Catalog.Registry registry) => registry.Remove("unit");
                    internal static int Sized(Catalog.Registry registry) => registry.Size("unit");
                    internal static int Ranked(Catalog.Registry registry) => registry.Rank("unit");
                    internal static int Slotted(Catalog.Registry registry) => registry.Slot("unit");
                    internal static int Weighed(Catalog.Registry registry) => registry.Weigh("unit");
                    internal static int Calculated(Catalog.Registry registry) => registry.Calculate("unit");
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
                        internal long Count(string name) => name.Length;
                        internal bool TryCount(string name, out int counted) => (counted = name.Length) > 0;
                        internal void Remove(string name) => _ = name;
                        internal bool TryRemove(string name, out bool removed) => removed = name.Length > 0;
                        internal int Size(string name) => name.Length;
                        internal static bool TrySize(string name, out int size) => (size = name.Length) > 0;
                        internal int Rank(string name) => name.Length;
                        internal int TryRank(string name, out int rank) => rank = name.Length;
                        internal int Slot(string name) => name.Length;
                        internal bool TrySlot(string name, ref int slot) => (slot = name.Length) > 0;
                        internal int Weigh(string name) => name.Length;
                        internal bool TryWeigh(object name, out int weight) => (weight = name.GetHashCode()) > 0;
                        internal int Calculate(string name) => name.Length;
                        internal bool TryCalculate(string name, out int count) => (count = name.Length) > 0;
                        internal int Classify(string name) => TryClassify(name, out var count) ? count : throw new System.ArgumentException();
                        private bool TryClassify(string name, out int count) => (count = name.Length) > 0;
                    }
                }
                """,
            ExpectedDiagnostics = {
                Diagnostic("TRZ3110").WithLocation(0).WithArguments("registry.Find(name)", "TryFind"),
                Diagnostic("TRZ3110").WithLocation(1).WithArguments("Catalog.Registry.Parse(text)", "TryParse"),
                Diagnostic("TRZ3110").WithLocation(2).WithArguments("registry.Pick<T>(name)", "TryPick"),
                Diagnostic("TRZ3110").WithLocation(3).WithArguments("registry.Locate(name)", "TryLocate"),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task ReportsReadsOfCallerSuppliedMapsAndKeepsDerivedTablesAndExactGuards()
        => new CSharpAnalyzerTest<TrySiblingRule> {
            TestCode = """
                using System.Collections.Generic;
                using System.Linq;

                internal static class Indexed {
                    internal static int Unlisted(Dictionary<string, int> entries) => {|#1:entries["unit"]|};
                    internal static void Stored(IDictionary<string, int> entries, int value) => entries["unit"] = value;
                    internal static int Unrelated(IDictionary<string, int> entries, IDictionary<string, int> other, string key) =>
                        other.ContainsKey(key) ? {|#2:entries[key]|} : -1;
                    internal static int Guarded(IDictionary<string, int> entries, string key) => entries.ContainsKey(key) ? entries[key] : -1;
                    internal static int GuardClause(IDictionary<string, int> entries, string key) {
                        if (!entries.ContainsKey(key)) return -1;
                        return entries[key];
                    }
                    internal static int ChangedKey(IDictionary<string, int> entries, string key, string next) {
                        if (!entries.ContainsKey(key)) return -1;
                        key = next;
                        return {|#5:entries[key]|};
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
            ExpectedDiagnostics = {
                Diagnostic("TRZ3110").WithLocation(1).WithArguments("""entries["unit"]""", "TryGetValue"),
                Diagnostic("TRZ3110").WithLocation(2).WithArguments("entries[key]", "TryGetValue"),
                Diagnostic("TRZ3110").WithLocation(3).WithArguments("map[key]", "TryGetValue"),
                Diagnostic("TRZ3110").WithLocation(4).WithArguments("entries[key]", "TryGetValue"),
                Diagnostic("TRZ3110").WithLocation(5).WithArguments("entries[key]", "TryGetValue"),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task ChecksLiteralByteWidthAndTheLengthGuardOfTheSpanActuallyRead()
        => new CSharpAnalyzerTest<TrySiblingRule> {
            TestCode = """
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
            ExpectedDiagnostics = {
                Diagnostic("TRZ3110").WithLocation(0).WithArguments("""BinaryPrimitives.ReadUInt32BigEndian("é"u8)""", "TryReadUInt32BigEndian"),
                Diagnostic("TRZ3110").WithLocation(1).WithArguments("BinaryPrimitives.ReadUInt32BigEndian(source)", "TryReadUInt32BigEndian"),
                Diagnostic("TRZ3110").WithLocation(2).WithArguments("BinaryPrimitives.ReadUInt32BigEndian(source)", "TryReadUInt32BigEndian"),
                Diagnostic("TRZ3110").WithLocation(3).WithArguments("BinaryPrimitives.ReadUInt32BigEndian(source)", "TryReadUInt32BigEndian"),
                Diagnostic("TRZ3110").WithLocation(4).WithArguments("int.Parse(text)", "TryParse"),
                Diagnostic("TRZ3110").WithLocation(5).WithArguments("int.Parse(provider: System.Globalization.CultureInfo.InvariantCulture, s: text)", "TryParse"),
            },
        }.RunAsync(TestContext.Current.CancellationToken);
}
