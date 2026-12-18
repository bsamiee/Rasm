using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.OutcomeConversion;

public sealed class OptionalFailureFieldTests : CodeFixVerifier<OptionalFailureFieldRule, CSharpCodeFix, CSharpCodeFixTest<OptionalFailureFieldRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task OnlyAFlagThatTracksTheSameImmutableOutcomeIsRedundant()
        => VerifyAnalyzerAsync(
            """
        using System;
        using LanguageExt;
        using LanguageExt.Common;

        internal sealed class Settlement {
            internal Fin<Unit> Transfer { get; }
            internal bool Paid { get; }
            internal bool Notify { get; }

            internal Settlement(Fin<Unit> transfer, bool notify) {
                Transfer = transfer;
                {|#1:Paid = Transfer.IsSucc|};
                Notify = notify;
            }
        }

        internal sealed class Receipt(Option<Error> failure, Option<Error> previous) {
            internal readonly Option<Error> Failure = failure;
            internal readonly bool Printed {|TRZ1020:= failure.IsNone|};
            internal readonly bool PreviouslyPrinted = previous.IsNone;
        }

        internal sealed class Retry {
            public Option<Error> Failure { get; private set; }
            public bool InitiallyFailed { get; }

            internal Retry(Option<Error> failure) {
                Failure = failure;
                InitiallyFailed = Failure.IsSome;
            }

            internal void Update(Option<Error> failure) => Failure = failure;
        }

        internal sealed record Attempt {
            public bool InitiallyFailed { get; }
            public Option<Error> Failure { get; init; }

            internal Attempt(Option<Error> failure) {
                Failure = failure;
                InitiallyFailed = Failure.IsSome;
            }

            internal Attempt Retried(Option<Error> failure) => this with { Failure = failure };
        }

        internal sealed class Accepted {
            public bool Completed { get; }
            public Option<Error> Failure { get; }

            internal Accepted(Option<Error> failure) {
                Failure = failure;
                Completed = Failure.IsNone;
            }

            internal Accepted(Accepted previous, Option<Error> failure) {
                Failure = failure;
                Completed = previous.Failure.IsNone;
            }
        }

        internal sealed class Rejected {
            public bool Completed { get; }
            public Exception? Failure { get; }

            internal Rejected(bool completed) {
                Completed = completed;
                {|#0:Failure = Completed ? null : new InvalidOperationException()|};
            }
        }
        """,
            Diagnostic("TRZ1020").WithLocation(0).WithArguments("Failure", "Completed", "a `Fin<T>` or a union with one case per result state"),
            Diagnostic("TRZ1020").WithLocation(1).WithArguments("Transfer", "Paid", "a `Fin<T>` or a union with one case per result state"));
}
