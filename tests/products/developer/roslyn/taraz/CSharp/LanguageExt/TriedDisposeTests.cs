using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TriedDisposeTests : CSharpRuleTest<EffectReleaseRule> {
    [Fact]
    public Task OnlyAnImmediatelyRunUnconditionalReleaseCanMoveToTheResourceScope()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.IO;
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Released {
            internal static Fin<Unit> Disposed() {
                MemoryStream created = new();
                return {|TNET0903:Try.lift(created.Dispose).Run()|};
            }
            internal static Fin<Unit> Closed() {
                MemoryStream created = new();
                return {|TNET0903:Try.lift(() => created.Dispose()).Run()|};
            }
            internal static Fin<Unit> Passed(IDisposable resource) => Try.lift(resource.Dispose).Run();
            internal static Try<Unit> Deferred() {
                MemoryStream created = new();
                return Try.lift(() => created.Dispose());
            }
            internal static Fin<Unit> Conditional(bool owns) {
                MemoryStream created = new();
                return Try.lift(() => { if (owns) created.Dispose(); }).Run();
            }
            internal static Fin<Unit> Commit() {
                MemoryStream created = new();
                return Try.lift(() => { created.Flush(); created.Dispose(); }).Run();
            }
            internal static IO<MemoryStream> Scoped() => use(static () => new MemoryStream(), static stream => stream.Dispose());
        }
        """);

    [Fact]
    public Task AReferencedRoleMustIdentifyTheAsyncDisposalThatLanguageExtWillCall()
        => VerifyAsync(new() {
            Dependency = """
                using System;
                using System.Reflection;
                using System.Threading.Tasks;

                [assembly: AssemblyMetadata("Taraz.MemberRole", "M:Session`1.DisposeAsync;SuspendingDisposal")]
                [assembly: AssemblyMetadata("Taraz.MemberRole", "M:Channel.System#IAsyncDisposable#DisposeAsync;SuspendingDisposal")]
                [assembly: AssemblyMetadata("Taraz.MemberRole", "M:Other.DisposeAsync;SuspendingDisposal")]

                public sealed class Session<T> : IAsyncDisposable {
                    public ValueTask DisposeAsync() => default;
                }

                public sealed class Channel : IDisposable, IAsyncDisposable {
                    public void Dispose() { }
                    ValueTask IAsyncDisposable.DisposeAsync() => default;
                }

                public sealed class Other : IAsyncDisposable {
                    public ValueTask DisposeAsync() => default;
                    ValueTask IAsyncDisposable.DisposeAsync() => default;
                }
                """,
            TestCode = """
                using LanguageExt;
                using static LanguageExt.Prelude;

                internal static class Views {
                    internal static IO<Unit> Read(IO<Session<int>> open) => {|#0:useAsync(open)|}.Map(_ => unit).{|#1:Bracket()|};
                    internal static IO<Unit> Drain(IO<Channel> open) => {|#2:use(open)|}.Map(_ => unit).{|#3:Bracket()|};
                    internal static IO<Unit> OtherDisposal(IO<Other> open) => useAsync(open).Map(_ => unit).Bracket();
                    internal static IO<Unit> ExplicitRelease(IO<Channel> open) => use(open, held => held.Dispose()).Map(_ => unit).Bracket();
                }
                """,
        }, ErrorsAt("TNET0907", (0, 1), (2, 3)));

    [Fact]
    public Task TheReleaseMayReturnTheRegisteredResourcesSuspendingEffectDirectly()
        => VerifyAsync(new() {
            MemberRoles = """
                M:Session.Close;SuspendingDisposal
                O:Scopes.Register;BlockingRelease
                """,
            TestCode = """
                using System;
                using LanguageExt;
                using static LanguageExt.Prelude;

                internal sealed class Session {
                    internal IO<Unit> Close() => IO.liftAsync(async () => { await System.Threading.Tasks.Task.Yield(); return unit; });
                    internal IO<Unit> Flush() => unitIO;
                }

                internal static class Scopes {
                    internal static IO<T> Register<T>(IO<T> open, Func<T, IO<Unit>> release) => use(open, release);
                    internal static IO<Session> Held(IO<Session> open) => {|#0:use(open, static held => {|#1:held.Close()|})|};
                    internal static IO<Session> Wrapped(IO<Session> open) => {|#2:Register(open, static held => {|#3:held.Close()|})|};
                    internal static IO<Session> Sync(IO<Session> open) => use(open, static held => held.Flush());
                    internal static IO<Session> Another(IO<Session> open, Session other) => use(open, _ => other.Close());
                    internal static IO<Unit> Awaited(Session session) => session.Close();
                }
                """,
        }, ErrorsAt("TNET0907", (0, 1), (2, 3)));
}
