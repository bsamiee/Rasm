using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class OptionalFailureFieldTests : CSharpAnalyzerVerifier<OptionalFailureFieldAnalyzer> {
    [Fact]
    public Task ReportsStoredOutcomeFlagsAndAcceptsIndependentSettings() => VerifyAnalyzerAsync(
        """
        using System;
        using LanguageExt;
        using LanguageExt.Common;

        internal sealed record Dialog(bool Modal, Fin<Unit> Valid);

        internal sealed record Receipt(bool Printed, Option<Error> Failure);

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
                {|#0:Completed = Failure.IsNone|};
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
                {|#1:Failure = Completed ? null : new InvalidOperationException()|};
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Failure", "Completed"),
        Diagnostic().WithLocation(1).WithArguments("Failure", "Completed"));
}
