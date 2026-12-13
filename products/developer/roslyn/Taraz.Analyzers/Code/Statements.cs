using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StatementAnalyzer() : RuleAnalyzer(Descriptors.Statement) {
    private static readonly ImmutableArray<string> s_spans = ["System.Span`1", "System.ReadOnlySpan`1"];

    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        ImmutableArray<INamedTypeSymbol> spans = WellKnownTypeProvider.GetOrCreate(compilation).Present(s_spans);
        static bool Hosted(ISymbol owner) =>
            owner is IMethodSymbol { ReturnsVoid: true } method
            && (Overridden(method).Skip(1).Any(static held => !Sourced(held))
                || method.ExplicitInterfaceImplementations.Any(static held => !Sourced(held))
                || method.ContainingType.AllInterfaces.SelectMany(static held => held.GetMembers()).Any(held => !Sourced(held) && Implements(method, held)));
        bool Kernel(ILoopOperation loop, ISymbol owner) =>
            owner is IMethodSymbol method && method.Parameters.Any(parameter => Among(parameter.Type, spans))
            && loop.Body.Descendants().Any(held => held is IAssignmentOperation { Target: IPropertyReferenceOperation { Property.IsIndexer: true, Instance.Type: var indexed } } && Among(indexed, spans));
        static ISymbol? Assigned(IOperation? step) => step is IAssignmentOperation { Target: var target } ? Target(Stripped(target)) ?? Variable(Stripped(target)) : null;
        static IOperation? Single(IOperation? branch) =>
            branch switch {
                IBlockOperation block => Sole(block),
                IExpressionStatementOperation statement => Stripped(statement.Operation),
                _ => branch,
            };
        static bool Returned(IOperation? branch) => Single(branch) is IReturnOperation { ReturnedValue: not null };
        static ImmutableArray<IOperation> Steps(ISwitchCaseOperation section) => [.. section.Body.Where(static step => step is not IBranchOperation { BranchKind: BranchKind.Break })];
        static bool Chained(IConditionalOperation conditional) => conditional.Parent is IConditionalOperation outer && outer.WhenFalse == conditional;
        static bool Shaped(IOperation statement) =>
            statement switch {
                IConditionalOperation { WhenTrue: var yes, WhenFalse: { } no } =>
                    (Assigned(Single(yes)) is { } target && Same(Assigned(Single(no)), target)) || (Returned(yes) && Returned(no)),
                IConditionalOperation { WhenTrue: var yes, WhenFalse: null, Parent: IBlockOperation { Operations: var steps } } conditional =>
                    Returned(yes) && steps.ElementAtOrDefault(steps.IndexOf(conditional) + 1) is IReturnOperation { ReturnedValue: not null },
                ISwitchOperation { Cases: var cases } =>
                    cases.Select(Steps).ToImmutableArray() is var bodies
                    && bodies.All(static body => body is [var only] && (Returned(only) || Assigned(Single(only)) is not null))
                    && !bodies.Select(static body => Assigned(Single(body[0]))).Distinct(SymbolEqualityComparer.Default).Skip(1).Any(),
                _ => false,
            };
        static ILocalSymbol? Reassigned(IOperation operation) =>
            (operation switch { IAssignmentOperation assignment => assignment.Target, IIncrementOrDecrementOperation step => step.Target, _ => null })
                is ILocalReferenceOperation { IsDeclaration: false, Local: { IsRef: false, IsConst: false } local } ? local : null;
        bool Exempt(IOperation operation, ISymbol owner) =>
            Hosted(owner) || Chain(operation, static held => held.Parent).OfType<ILoopOperation>().Any(loop => Kernel(loop, owner));
        return [new Rule.Operations<IOperation>([OperationKind.Loop, OperationKind.Conditional, OperationKind.Switch, OperationKind.SimpleAssignment, OperationKind.CompoundAssignment,
            OperationKind.Increment, OperationKind.Decrement, OperationKind.CoalesceAssignment], (operation, analysis) =>
            (Exempt(operation, analysis.ContainingSymbol) ? default : operation switch {
                ILoopOperation loop => (Head: loop.Syntax.GetFirstToken().ValueText, Kind: "loop", Form: "a query or `Fold`"),
                IConditionalOperation { Type: null } conditional when !Chained(conditional) && !Shaped(conditional) =>
                    (Head: conditional.Syntax.GetFirstToken().ValueText, Kind: "statement conditional", Form: "a `switch` or `?:` expression"),
                ISwitchOperation switched when !Shaped(switched) => (Head: switched.Syntax.GetFirstToken().ValueText, Kind: "switch statement", Form: "a `switch` expression"),
                _ when Reassigned(operation) is { } local
                    && Ancestor<ILoopOperation>(operation, loop => loop.Locals.Contains(local, SymbolEqualityComparer.Default)) is null
                    && Ancestor<IOperation>(operation, static held => held is IConditionalOperation or ISwitchOperation && Shaped(held)) is null =>
                    (Head: local.Name, Kind: "reassigned local", Form: "one binding per value, or `with` for a changed copy"),
                _ => default,
            }) is { Head: { } head, Kind: var kind, Form: var form }
                ? [Diagnostic.Create(Descriptors.Statement, operation.Syntax.GetFirstToken().GetLocation(), head, kind, form)]
                : [])];
    }
}
