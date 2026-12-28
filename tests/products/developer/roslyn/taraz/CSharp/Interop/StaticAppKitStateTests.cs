using Taraz.CSharp.Interop;
using Xunit;

namespace Taraz.Tests.CSharp.Interop;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StaticAppKitStateTests : CSharpRuleTest<StaticAppKitStateRule> {
    [Fact]
    public Task AStaticInitializerTouchesAppKitOnlyWhenItEvaluatesTheColor()
        => VerifyAnalyzerAsync(
            """
            using System;
            using AppKit;

            internal static class Palette {
                internal static NSColor Accent { get; } = {|TNET0703:NSColor.Red|};
                internal const string Property = nameof(NSColor.Red);
                internal static readonly Func<NSColor> Factory = static () => NSColor.Red;
                internal static readonly Lazy<NSColor> Later = new(() => NSColor.Red);
                internal static NSColor Current => NSColor.Red;
                internal static readonly NSColor Eager = {|TNET0703:NSColor.Red|};
            }
            """);
}
