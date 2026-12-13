using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Rasm.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StatementAnalyzer() : RasmAnalyzer(Descriptors.Statement) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        ImmutableArray<INamedTypeSymbol> spans = [.. new[] { "System.Span`1", "System.ReadOnlySpan`1" }.Select(compilation.GetTypeByMetadataName).OfType<INamedTypeSymbol>()];
        bool Spanned(ITypeSymbol? type) => type is not null && Among(type.OriginalDefinition, spans);
        static bool Hosted(ISymbol owner) =>
            owner is IMethodSymbol { ReturnsVoid: true } method
            && (Overridden(method).Skip(1).Any(static held => !Sourced(held))
                || method.ExplicitInterfaceImplementations.Any(static held => !Sourced(held))
                || method.ContainingType.AllInterfaces.SelectMany(static held => held.GetMembers()).Any(held => !Sourced(held) && Implements(method, held)));
        bool Kernel(ILoopOperation loop, ISymbol owner) =>
            owner is IMethodSymbol method && method.Parameters.Any(parameter => Spanned(parameter.Type))
            && loop.Body.Descendants().Any(held => held is IAssignmentOperation { Target: IPropertyReferenceOperation { Property.IsIndexer: true, Instance.Type: var indexed } } && Spanned(indexed));
        static ISymbol? Assigned(IOperation? step) => step is IAssignmentOperation { Target: var target } ? Target(Stripped(target)) ?? Variable(Stripped(target)) : null;
        static IOperation? Single(IOperation? branch) => branch is IBlockOperation block ? Sole(block) : branch is IExpressionStatementOperation statement ? Stripped(statement.Operation) : branch;
        static bool Returned(IOperation? branch) => Single(branch) is IReturnOperation { ReturnedValue: not null };
        static bool Shaped(IOperation statement) =>
            statement switch {
                IConditionalOperation { WhenTrue: var yes, WhenFalse: { } no } =>
                    (Assigned(Single(yes)) is { } target && Same(Assigned(Single(no)), target)) || (Returned(yes) && Returned(no)),
                IConditionalOperation { WhenTrue: var yes, WhenFalse: null, Parent: IBlockOperation block } conditional =>
                    Returned(yes) && block.Operations.SkipWhile(held => held != conditional).Skip(1).FirstOrDefault() is IReturnOperation { ReturnedValue: not null },
                ISwitchOperation { Cases: var cases } => cases.Select(static section => section.Body.Where(static step => step is not IBranchOperation { BranchKind: BranchKind.Break }).ToImmutableArray())
                    .ToImmutableArray() is var bodies && bodies.All(static body => body is [var only] && (Returned(only) || Assigned(Single(only)) is not null))
                    && bodies.Select(static body => Assigned(Single(body[0]))).Distinct(SymbolEqualityComparer.Default).Count() <= 1,
                _ => false,
            };
        bool Exempt(IOperation operation, ISymbol owner) =>
            Hosted(owner) || Chain(operation, static held => held.Parent).OfType<ILoopOperation>().Any(loop => Kernel(loop, owner));
        return [new Rule.Operations<IOperation>([OperationKind.Loop, OperationKind.Conditional, OperationKind.Switch, OperationKind.SimpleAssignment, OperationKind.CompoundAssignment,
            OperationKind.Increment, OperationKind.Decrement, OperationKind.CoalesceAssignment], (operation, analysis) =>
            (Exempt(operation, analysis.ContainingSymbol) ? default : operation switch {
                ILoopOperation loop => (Head: loop.Syntax.GetFirstToken().ValueText, Kind: "loop", Form: "a query or `Fold`"),
                IConditionalOperation { Type: null } conditional when !(conditional.Parent is IConditionalOperation outer && outer.WhenFalse == conditional) && !Shaped(conditional) =>
                    (Head: conditional.Syntax.GetFirstToken().ValueText, Kind: "statement conditional", Form: "a `switch` or `?:` expression"),
                ISwitchOperation switched when !Shaped(switched) => (Head: switched.Syntax.GetFirstToken().ValueText, Kind: "switch statement", Form: "a `switch` expression"),
                IAssignmentOperation or IIncrementOrDecrementOperation when operation.ChildOperations.First() is ILocalReferenceOperation { IsDeclaration: false, Local: { IsRef: false, IsConst: false } local }
                    && !Chain(operation.Parent, static held => held.Parent).OfType<ILoopOperation>().Any(loop => loop.Locals.Contains(local, SymbolEqualityComparer.Default))
                    && !Chain(operation.Parent, static held => held.Parent).Any(held => held is IConditionalOperation or ISwitchOperation && Shaped(held)) =>
                    (Head: local.Name, Kind: "reassigned local", Form: "one binding per value, or `with` for a changed copy"),
                _ => default,
            }) is { Head: { } head, Kind: var kind, Form: var form }
                ? [Diagnostic.Create(Descriptors.Statement, operation.Syntax.GetFirstToken().GetLocation(), head, kind, form)]
                : [])];
    }
}
