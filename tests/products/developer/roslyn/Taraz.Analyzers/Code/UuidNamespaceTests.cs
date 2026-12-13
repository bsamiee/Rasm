using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class UuidNamespaceTests : CSharpAnalyzerVerifier<UuidNamespaceAnalyzer> {
    [Fact]
    public Task ReportsCanonicalNamespaceConstructorsAndParsers() => VerifyAnalyzerAsync(
        """
        using System;
        using UUIDNext;

        internal static class Identity {
            internal static Guid Host(string name) =>
                Uuid.NewNameBased({|TRZ3034:new Guid("6ba7b810-9dad-11d1-80b4-00c04fd430c8")|}, name);

            internal static Guid Address(string uri) =>
                Uuid.NewNameBased(name: uri, namespaceId: {|TRZ3034:Guid.ParseExact("6BA7B8119DAD11D180B400C04FD430C8", "N")|});

            internal static Guid Object(string name) =>
                Uuid.NewNameBased({|TRZ3034:Guid.Parse("6ba7b812-9dad-11d1-80b4-00c04fd430c8")|}, name);

            internal static Guid Reordered(string name) =>
                Uuid.NewNameBased({|#0:new Guid(k: 0xc8, a: 0x6ba7b810u, b: 0x9dad, c: 0x11d1,
                    d: 0x80, e: 0xb4, f: 0, g: 0xc0, h: 0x4f, i: 0xd4, j: 0x30)|}, name);

            internal static Guid Directory(string name) =>
                Uuid.NewNameBased({|TRZ3034:new Guid("6ba7b814-9dad-11d1-80b4-00c04fd430c8")|}, name);

            internal static Guid Enterprise(string name) =>
                Uuid.NewNameBased({|TRZ3034:new Guid(0x47fbdabb, 0xf2e4, 0x55f0, 0xbb, 0x39, 0x36, 0x20, 0xc2, 0xf6, 0xdf, 0x4e)|}, name);
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Uuid", "Namespace", "DNS"));

    [Fact]
    public Task PreservesCustomNamespacesAndActualParsing() => VerifyAnalyzerAsync(
        """
        using System;
        using UUIDNext;

        internal static class Identity {
            internal static Guid Own(string uri) => Uuid.NewNameBased(new Guid("6ba7b811-9dad-11d1-80b4-00c04fd430c9"), uri);
            internal static Guid Host(string name) => Uuid.NewNameBased(Uuid.Namespace.DNS, name);
            internal static Guid Supplied(string owner, string name) => Uuid.NewNameBased(Guid.Parse(owner), name);
            internal static Guid RejectsBadFormat(string uri) => Uuid.NewNameBased(Guid.ParseExact("6ba7b811-9dad-11d1-80b4-00c04fd430c8", "N"), uri);
            internal static Guid Independent() => Guid.Parse("6ba7b811-9dad-11d1-80b4-00c04fd430c8");
        }
        """);
}
