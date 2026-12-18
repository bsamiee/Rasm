using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.EffectExecution;

public sealed class LeaseIdentityTests : CodeFixVerifier<LeaseIdentityRule, CSharpCodeFix, CSharpCodeFixTest<LeaseIdentityRule, CSharpCodeFix>, DefaultVerifier> {
    private static readonly (string Path, string Content) s_roles = MetadataReferences.Table(typeof(CSharpCodeFix).Assembly, "MemberRoles.txt");

    [Fact]
    public Task ReleasesKeyedByContentEqualValuesShareOneRegistration()
        => new CSharpCodeFixTest<LeaseIdentityRule, CSharpCodeFix> {
            TestCode = """
                using Foundation;
                using LanguageExt;
                using static LanguageExt.Prelude;

                internal static class Leases {
                    internal static IO<nuint> Merged()
                        => {|TRZ1033:use(static () => new NSMutableDictionary())|}
                            .Bind(static first => {|TRZ1033:use(static () => new NSDictionary())|}.Map(second => first.Count + second.Count))
                            .Bracket();

                    internal static IO<nuint> Counted() => use(static () => new NSMutableDictionary()).Map(static map => map.Count).Bracket();

                    internal static IO<nuint> Measured() => use(static () => new NSMutableDictionary()).Map(static map => map.Count);
                }
                """,
            TestState = { AdditionalFiles = { s_roles } },
        }.RunAsync(TestContext.Current.CancellationToken);
}
