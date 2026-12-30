using Taraz.CSharp;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class LeaseIdentityTests : CSharpRuleTest<EffectReleaseRule> {
    [Fact]
    public Task ReleasesKeyedByContentEqualValuesShareOneRegistration()
        => new CSharpCodeFixTest<EffectReleaseRule, CSharpCodeFix> {
            TestCode = """
                using Foundation;
                using LanguageExt;
                using static LanguageExt.Prelude;

                internal static class Leases {
                    internal static IO<nuint> Merged()
                        => {|TNET0908:use(static () => new NSMutableDictionary())|}
                            .Bind(static first => {|TNET0908:use(static () => new NSDictionary())|}.Map(second => first.Count + second.Count))
                            .Bracket();

                    internal static IO<nuint> Counted() => use(static () => new NSMutableDictionary()).Map(static map => map.Count).Bracket();

                    internal static IO<nuint> Measured() => use(static () => new NSMutableDictionary()).Map(static map => map.Count);
                }
                """,
        }.RunAsync(TestContext.Current.CancellationToken);
}
