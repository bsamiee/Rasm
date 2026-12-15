extern alias code;

using System.Collections.Generic;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class SourceCalls() : code::Taraz.Analyzers.RuleSource(Descriptors.s_resultLift) {
    internal override IEnumerable<Rule> Rules(Host host) => [
        new Rule.Operation([OperationKind.Invocation], static (operation, analysis) => {
            if (operation is IInvocationOperation { SemanticModel: { } model, TargetMethod.DeclaringSyntaxReferences: [var declared] } call)
                analysis.ReportDiagnostic(Descriptors.s_resultLift.With(
                    call.Syntax.GetLocation(), model,
                    Rewritten(call, declared.GetSyntax(analysis.CancellationToken), analysis.Compilation, analysis.CancellationToken), analysis.CancellationToken));
        }),
    ];

    private static ImmutableArray<Edit> Rewritten(IInvocationOperation call, SyntaxNode declaration, Compilation compilation, CancellationToken token)
        => call.TargetMethod.GetAttributes() is [{ ConstructorArguments: [{ Value: string template }] }] ? [Edits.Replace(call.Syntax, Filled(template, call.Arguments[0].Value))]
            : declaration is MethodDeclarationSyntax { ExpressionBody.Expression: var body } ? [
                Edits.Fold(
                    call.Syntax, body,
                    call.Arguments.ToImmutableDictionary(static ISymbol (argument) => argument.Parameter!, static argument => argument.Value.Syntax, SymbolEqualityComparer.Default),
                    compilation.GetSemanticModel(body.SyntaxTree), token),
                Edits.Remove(declaration, token),
            ]
            : [];

    private static Rewrite Filled(string template, IOperation operand) {
        string[] literals = template.Split("{0}");
        Rewrite rewrite = new(template.Length, literals.Length - 1);
        rewrite.AppendLiteral(literals[0]);
        foreach (string literal in literals.Skip(1)) {
            rewrite.AppendFormatted(operand);
            rewrite.AppendLiteral(literal);
        }

        return rewrite;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class EditTests : CSharpCodeFixVerifier<SourceCalls> {
    [Theory]
    [InlineData("{0}\n.CompareTo(0)", "value")]
    [InlineData("(int){0}.CompareTo(0)", "value")]
    [InlineData("({0}.CompareTo(0))", "value")]
    [InlineData("Kept<int>({0}.CompareTo(0))", "value")]
    [InlineData("{0} is var held ? held : 0", "value")]
    [InlineData("Reader.Kept({0}.CompareTo(0))", "value")]
    [InlineData("{0} > 0 ? {0} > 1 ? {0} > 2 ? {0} > 3 ? 4 : 3 : 2 : 1 : 0", "value")]
    [InlineData("{0} > 0", "value")]
    [InlineData("{0}.CompareTo(0)", "value + 1")]
    [InlineData("{0}.CompareTo(0)", "value /* measured */")]
    public Task ReportsWithoutARewriteThatCostsMoreOrBindsOtherwise(string template, string argument)
        => VerifyUnfixedAsync(Stepped(template, $"[|Step({argument})|]"));

    [Theory]
    [InlineData("{0}.CompareTo(0)", "value.CompareTo(0).CompareTo(0)", 1)]
    [InlineData("{0} + 1", "value + 1 + 1", 2)]
    public Task AppliesAnEditInsideAnOperandFirstAndLeavesALooserOneForTheNextPass(string template, string rewritten, int passes)
        => VerifyAsync(new() {
            TestCode = Stepped(template, "[|Step([|Step(value)|])|]"),
            FixedCode = Stepped(template, rewritten),
            NumberOfFixAllIterations = passes,
        });

    [Fact]
    public Task FoldsAMemberOfAnotherFileAndCountsItsDeclarationAsReplaced()
        => VerifyAsync(new() {
            TestState = {
                Sources = {
                    """
                    using System;

                    public static partial class Reader {
                        public static int Of(int value) => [|Root(value + 1)|];
                    }
                    """,
                    """
                    using System;

                    public static partial class Reader {
                        public static double Start => Math.PI;

                        private static int Root(int held) => (int)Math.Sqrt(held);
                    }
                    """,
                },
            },
            FixedState = {
                Sources = {
                    """
                    using System;

                    public static partial class Reader {
                        public static int Of(int value) => (int)Math.Sqrt(value + 1);
                    }
                    """,
                    """
                    using System;

                    public static partial class Reader {
                        public static double Start => Math.PI;
                    }
                    """,
                },
            },
        });

    [Fact]
    public Task ReportsWithoutAFoldWhoseBodyCapturesTheArgument()
        => VerifyUnfixedAsync("""
            using System;

            public static class Reader {
                public static Func<int, bool> Of(int value) => [|Above(value)|];

                private static Func<int, bool> Above(int limit) => value => value > limit;
            }
            """);

    private static string Stepped(string template, string read) => $$"""
        using System.ComponentModel;

        public static class Reader {
            public static T Kept<T>(T value) => value;

            public static int Of(int value) => {{read}};

            [Description({{SymbolDisplay.FormatLiteral(template, quote: true)}})]
            private static int Step(int value) => value;
        }
        """;
}
