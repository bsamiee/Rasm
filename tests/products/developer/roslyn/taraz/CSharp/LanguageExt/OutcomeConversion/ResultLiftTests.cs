using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.OutcomeConversion;

public sealed class ResultLiftTests : CodeFixVerifier<ResultLiftRule, CSharpCodeFix, CSharpCodeFixTest<ResultLiftRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task RewritesFinFactoryReturnedFromCallbackToValue()
        => VerifyCodeFixAsync(
            """
        using System;
        using LanguageExt;
        using LanguageExt.Common;

        internal static class CallbackReturn {
            internal static R Switch<R>(int value, Func<int, R> positive, Func<int, R> negative) => value > 0 ? positive(value) : negative(value);
            internal static Fin<int> Switched(int value) => Switch(value, static held => Fin.Succ(held), static _ => {|TRZ1001:Fin.Fail<int>(Error.New("negative"))|});
            internal static Fin<int> Matched(Option<int> value) => value.Match(Some: static held => Fin.Succ(held), None: static () => {|TRZ1001:Fin.Fail<int>(
                Error.New("none"))|});
        }
        """,
            """
        using System;
        using LanguageExt;
        using LanguageExt.Common;

        internal static class CallbackReturn {
            internal static R Switch<R>(int value, Func<int, R> positive, Func<int, R> negative) => value > 0 ? positive(value) : negative(value);
            internal static Fin<int> Switched(int value) => Switch(value, static held => Fin.Succ(held), static _ => Error.New("negative"));
            internal static Fin<int> Matched(Option<int> value) => value.Match(Some: static held => Fin.Succ(held), None: static () => Error.New("none"));
        }
        """);

    [Fact]
    public Task RewritesFactoryOrCastInConditionalOrSwitchArmToValue()
        => VerifyCodeFixAsync(
            """
        using LanguageExt;
        using LanguageExt.Common;
        using static LanguageExt.Prelude;

        internal static class ConvertedArm {
            internal static Validation<Error, Unit> Checked(bool held) => held ? {|TRZ1001:Success<Error, Unit>(unit)|} : Error.New("refused");
            internal static Fin<int> Arm(int count) => count switch { > 0 => {|TRZ1001:(Fin<int>)count|}, _ => Error.New("empty") };
            internal static Validation<Error, int> Paired(bool held, int value) => (held ? Fin.Succ(value) : {|TRZ1001:Fin.Fail<int>(Error.New("refused"))|}).ToValidation();
            internal static Validation<Error, int> Resolved(bool held, Fin<int> value) => (held ? value : {|TRZ1001:Fin.Fail<int>(Error.New("refused"))|}).ToValidation();
            internal static Validation<Error, int> Armed(int count, Fin<int> value) => (count switch { > 0 => value, _ => {|TRZ1001:Fin.Succ(count)|} }).ToValidation();
        }
        """,
            """
        using LanguageExt;
        using LanguageExt.Common;
        using static LanguageExt.Prelude;

        internal static class ConvertedArm {
            internal static Validation<Error, Unit> Checked(bool held) => held ? unit : Error.New("refused");
            internal static Fin<int> Arm(int count) => count switch { > 0 => count, _ => Error.New("empty") };
            internal static Validation<Error, int> Paired(bool held, int value) => (held ? Fin.Succ(value) : Error.New("refused")).ToValidation();
            internal static Validation<Error, int> Resolved(bool held, Fin<int> value) => (held ? value : Error.New("refused")).ToValidation();
            internal static Validation<Error, int> Armed(int count, Fin<int> value) => (count switch { > 0 => value, _ => count }).ToValidation();
        }
        """);

    [Fact]
    public Task RewritesAFactoryInANestedCallbackWhoseSiblingStatesTheResultType()
        => VerifyCodeFixAsync(
            """
        using LanguageExt;

        internal static class SiblingArm {
            internal static Fin<int> Merged(Fin<int> solved, Fin<int> value) =>
                solved.Match(Succ: _ => value, Fail: error => value.Match(Succ: _ => Fin.Fail<int>(error), Fail: fault => {|TRZ1001:Fin.Fail<int>(error + fault)|}));
        }
        """,
            """
        using LanguageExt;

        internal static class SiblingArm {
            internal static Fin<int> Merged(Fin<int> solved, Fin<int> value) =>
                solved.Match(Succ: _ => value, Fail: error => value.Match(Succ: _ => Fin.Fail<int>(error), Fail: fault => error + fault));
        }
        """);

    [Fact]
    public Task IgnoresFactoryInferringArmLambdaLocalOrBindReturnType()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.Linq.Expressions;
        using System.Runtime.CompilerServices;
        using LanguageExt;
        using LanguageExt.Common;
        using static LanguageExt.Prelude;

        internal static class InferredTargets {
            internal static Fin<int> Unset(int count) => count switch { > 0 => (Fin<int>)count, _ => default! };
            internal static Validation<Error, int> Typed(bool held, int value) => (held ? Fin.Succ(value) : Error.New("refused")).ToValidation();
            internal static Validation<Error, int> Defaulted(int count) => (count switch { > 0 => default!, _ => Fin.Succ(count) }).ToValidation();
            internal static IO<Unit> Lifted(bool held) => IO.lift(() => held ? Fin.Succ(unit) : Error.New("refused"));
            internal static Func<int, Fin<int>> Wrapped() => fun(static (int held) => Fin.Succ(held));
            internal static Fin<int> Held(int value) {
                var held = Fin.Succ(value);
                return held;
            }
            private static bool Chosen(int value) => false;
            private static bool Chosen(Fin<int> value) => true;
            internal static bool Overloaded(int input) => Chosen(Fin.Succ(input));
            internal static bool OverloadedArm(int input, bool known) =>
                Chosen(known ? Fin.Succ(input) : default!);
            internal static Fin<int> Inferred(Fin<int> start) => start.Bind(value => Fin.Succ(value + 1));
            internal static string Spelling(int value) => Capture(Fin.Succ(value));
            internal static Expression<Func<Fin<int>>> Quoted(int value) => () => Fin.Succ(value);

            private static string Capture(Fin<int> value, [CallerArgumentExpression(nameof(value))] string expression = "") =>
                value.IsSucc ? expression : "";
        }
        """);

    [Fact]
    public Task ImplicitConversionsMustSelectTheSameSuccessOrFailureCase()
        => VerifyCodeFixAsync(
            """
        using System;
        using System.Threading.Tasks;
        using LanguageExt;
        using LanguageExt.Common;
        using static LanguageExt.Prelude;

        internal static class Spelled {
            internal static Fin<int> Arrow() => {|TRZ1001:Fin.Succ(1)|};
            internal static Fin<int> Returned() { return {|TRZ1001:Pure(1)|}; }
            internal static readonly Fin<int> Field = {|TRZ1001:new Fin<int>.Succ(1)|};
            internal static Fin<int> Property { get; } = {|TRZ1001:Fin.Fail<int>(Error.New("refused"))|};
            internal static Fin<int> Branched(bool held) => held ? {|TRZ1001:Fail(Error.New("refused"))|} : Branched(false);
            internal static Fin<int> Passed() { return Take({|TRZ1001:new Fin<int>.Fail(Error.New("refused"))|}); static Fin<int> Take(Fin<int> value) => value; }
            internal static Validation<Error, int> Assigned() { Validation<Error, int> held; held = {|TRZ1001:Success<Error, int>(1)|}; return held; }
            internal static Func<Validation<Error, int>> Deferred() => () => {|TRZ1001:Validation.Success<Error, int>(1)|};
            internal static Func<Task<Validation<Error, int>>> Awaited() => async () => { await Task.Yield(); return {|TRZ1001:Fail<Error, int>(Error.New("refused"))|}; };
            internal static Validation<Error, int> Refused() => {|TRZ1001:Validation.Fail<Error, int>(Error.New("refused"))|};
            internal static Fin<Expected> Narrowed() => {|TRZ1001:Fin.Succ(new Expected("held", 1, None))|};
            internal static Fin<Error> Ambiguous() => Fin.Succ(Error.New("held"));
            internal static Fin<string> Described() => Fin.Fail<string>("refused");
        }
        """,
            """
        using System;
        using System.Threading.Tasks;
        using LanguageExt;
        using LanguageExt.Common;
        using static LanguageExt.Prelude;

        internal static class Spelled {
            internal static Fin<int> Arrow() => 1;
            internal static Fin<int> Returned() { return 1; }
            internal static readonly Fin<int> Field = 1;
            internal static Fin<int> Property { get; } = Error.New("refused");
            internal static Fin<int> Branched(bool held) => held ? Error.New("refused") : Branched(false);
            internal static Fin<int> Passed() { return Take(Error.New("refused")); static Fin<int> Take(Fin<int> value) => value; }
            internal static Validation<Error, int> Assigned() { Validation<Error, int> held; held = 1; return held; }
            internal static Func<Validation<Error, int>> Deferred() => () => 1;
            internal static Func<Task<Validation<Error, int>>> Awaited() => async () => { await Task.Yield(); return Error.New("refused"); };
            internal static Validation<Error, int> Refused() => Error.New("refused");
            internal static Fin<Expected> Narrowed() => new Expected("held", 1, None);
            internal static Fin<Error> Ambiguous() => Fin.Succ(Error.New("held"));
            internal static Fin<string> Described() => Fin.Fail<string>("refused");
        }
        """);

    [Fact]
    public Task ReportsWithoutAFixAFactoryHoldingACommentOutsideItsValue()
        => new CSharpCodeFixTest<ResultLiftRule, CSharpCodeFix> {
            TestCode = """
        using LanguageExt;

        internal static class Commented {
            internal static Fin<int> Arrow() => {|TRZ1001:Fin.Succ(/* value */ 1)|};
        }
        """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
        }.RunAsync(TestContext.Current.CancellationToken);
}
