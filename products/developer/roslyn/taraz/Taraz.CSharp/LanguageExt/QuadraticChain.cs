using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.LanguageExt;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class QuadraticTraversalRule() : CompilationStartAnalyzer(Descriptors.QuadraticTraversal) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        ImmutableArray<ISymbol> binds = host.Members("O:LanguageExt.Trampoline`1.Bind");
        ImmutableArray<ISymbol> maps = host.Members("O:LanguageExt.Trampoline`1.Map", "O:LanguageExt.Trampoline`1.Select", "O:LanguageExt.Trampoline`1.SelectMany");
        ImmutableArray<ISymbol> pures = host.Members("O:LanguageExt.Trampoline.Pure");
        bool Sequential(IInvocationOperation call)
            => Receiver(call) is { } items && IsSame(items.Type, package.Seq)
            && (IsSame(call.Type, package.IO) || (call.Type is INamedTypeSymbol { TypeArguments: [var effect, _] } result
                && IsSame(result, package.Kind) && IsSame(effect, package.IOModule)));
        bool Recursive(IInvocationOperation call, CancellationToken token)
            => (IsOneOf(call.TargetMethod, maps) || (IsOneOf(call.TargetMethod, binds) && Argument(call, 0) is { } next && Lambda(next) is { Body: var body }
                    && SingleOperation(body) is IInvocationOperation { TargetMethod: var last } && IsOneOf(last, pures)))
            && ContainingSymbols(call.SemanticModel?.GetEnclosingSymbol(call.Syntax.SpanStart, token)).OfType<IMethodSymbol>()
                .Where(method => method.MethodKind is not MethodKind.AnonymousFunction && IsSame(method.ReturnType, package.Trampoline)).ToImmutableArray() is { IsEmpty: false } recurring
            && call.Instance is { } step && step.DescendantsAndSelf().Any(held => held is IInvocationOperation { TargetMethod: var called } && IsOneOf(called, recurring));
        return package.Kind is null ? [] : [new AnalyzerAction.MemberReference([.. package.Methods("TraverseM"), .. binds, .. maps], (found, analysis) => {
            if (found is IInvocationOperation call
                && (IsSame(call.TargetMethod.ContainingType, package.Trampoline)
                    ? Recursive(call, analysis.CancellationToken) ? "return `Trampoline.More` from `Bind`, which unwinds each step on the heap" : null
                    : Sequential(call) ? "use an ordered, linear traversal that shares one `IO` environment" : null) is { } remedy)
                analysis.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.QuadraticTraversal, NameLocation(call), call.Syntax is InvocationExpressionSyntax { Expression: var called } ? called : call.Syntax, remedy));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SeqSpreadRule() : CompilationStartAnalyzer(Descriptors.SeqSpread) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        ImmutableArray<INamedTypeSymbol> grown = [
            .. new[] { package.Seq, host.Type(typeof(ImmutableArray<>)), host.Type(typeof(List<>)) }.OfType<INamedTypeSymbol>(),
        ];
        ImmutableArray<ISymbol> joins = host.Members(
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Concat)}",
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Append)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Prepend)}");
        ImmutableArray<ISymbol> copies = host.Members(
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToArray)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToList)}",
            $"O:{typeof(ImmutableArray).FullName}.{nameof(ImmutableArray.ToImmutableArray)}");
        static bool Alike(ITypeSymbol? type, ITypeSymbol? other) => type is not null && SymbolEqualityComparer.Default.Equals(type, other);
        static IOperation? Step(IOperation copy) => FirstAncestor<IOperation>(copy, static step => step is IAnonymousFunctionOperation { Symbol.Parameters.Length: > 1 } or ILoopOperation);
        static bool Folded(IOperation copy, IParameterSymbol state)
            => Step(copy) is IAnonymousFunctionOperation folder && IsSame(state.ContainingSymbol, folder.Symbol)
            && ExplicitParent(folder) is IDelegateCreationOperation creation && ExplicitParent(creation) is IArgumentOperation {
                Parameter.OriginalDefinition.Type: INamedTypeSymbol { DelegateInvokeMethod: { Parameters: var taken, ReturnType: var returned } },
                Parent: IInvocationOperation { TargetMethod.OriginalDefinition: { ContainingType: var owner } fold },
            }
            && taken.Length > state.Ordinal && taken[state.Ordinal].Type is var held
            && (Alike(returned, held) || (returned is INamedTypeSymbol { TypeArguments: [.., var yielded] } && Alike(yielded, held)))
            && fold.Parameters.Select(static parameter => parameter.Type).Append(owner).Append(owner.ExtensionParameter?.Type)
                .Select(static operand => operand switch {
                    IArrayTypeSymbol { ElementType: var element } => element,
                    INamedTypeSymbol { TypeArguments: [.., var element] } => element,
                    _ => null,
                }).Any(element => taken.Any(parameter => parameter.Ordinal != state.Ordinal && Alike(parameter.Type, element)));
        static bool Looped(IOperation copy, ILocalSymbol state)
            => Step(copy) is ILoopOperation loop && state.DeclaringSyntaxReferences is [var declared] && !loop.Syntax.Span.Contains(declared.Span)
            && Iterate(ExplicitParent(copy), static held => held is IConditionalOperation or ISwitchExpressionArmOperation or ISwitchExpressionOperation ? ExplicitParent(held) : null).LastOrDefault()
                is ISimpleAssignmentOperation { Target: ILocalReferenceOperation { Local: var target } } && IsSame(target, state);
        static bool Replaces(IOperation copy, ISymbol member)
            => ExplicitParent(copy) switch {
                ISimpleAssignmentOperation { Target: IMemberReferenceOperation { Member: var target } } => IsSame(target, member),
                IArgumentOperation { Parameter.Name: var name, Parent: IObjectCreationOperation { Type: { IsRecord: true } made } }
                    => IsSame(made, member.ContainingType) && string.Equals(name, member.Name, StringComparison.Ordinal),
                ITupleOperation { Elements: var parts } => member is IFieldSymbol { CorrespondingTupleField: { } field }
                    && parts.TakeWhile(part => SkipConversions(part) != copy).Count() is var index && index < parts.Length
                    && string.Equals(field.Name, FormattableString.Invariant($"Item{index + 1}"), StringComparison.Ordinal),
                _ => false,
            };
        static bool Accumulates(IOperation copy, IOperation operand)
            => Alike(operand.Type, copy.Type) && operand switch {
                IParameterReferenceOperation { Parameter: var state } => Folded(copy, state),
                ILocalReferenceOperation { Local: var state } => Looped(copy, state),
                IMemberReferenceOperation { Instance: { } owner, Member: var member } => SkipConversions(owner) is IParameterReferenceOperation { Parameter: var state }
                    && Folded(copy, state) && Replaces(copy, member),
                _ => false,
            };
        bool Grows(ITypeSymbol? type) => type is IArrayTypeSymbol || IsOneOf(type, grown);
        void Report(IOperation copy, IOperation held, SyntaxNode added, ImmutableArray<Edit> edits, SemanticModel model, OperationAnalysisContext analysis)
            => analysis.ReportDiagnostic(Descriptors.SeqSpread.With(
                copy.Syntax.GetLocation(), model, edits, analysis.CancellationToken, copy.Syntax, held.Syntax, added,
                IsSame(copy.Type, package.Seq) ? "write `Add` or `Cons`" : "collect each part and assemble them once after the last step"));
        return [
            new AnalyzerAction.Operation([OperationKind.CollectionExpression], (operation, analysis) => {
                if (operation is ICollectionExpressionOperation { SemanticModel: { } model, Elements: [var first, .., var last] elements } collection && Grows(collection.Type)
                    && new[] { first, last }.OfType<ISpreadOperation>().FirstOrDefault(part => Accumulates(collection, SkipConversions(part.Operand))) is { Operand: var spread } copied
                    && !IsCapturedAsSyntax(collection, host) && elements.Remove(copied) is var added)
                    Report(collection, SkipConversions(spread), added[0].Syntax,
                        !IsSame(collection.Type, package.Seq) || added.Any(static part => part is ISpreadOperation) ? [] : (first == copied, package.Add, package.Cons, added) switch {
                            (true, { } add, _, _) => [Edits.Replace(collection.Syntax, $"{spread}.{add}({added:).Add(})")],
                            (false, _, { } prepended, [var item]) => [Edits.Replace(collection.Syntax, $"{item}.{prepended}({spread})")],
                            _ => [],
                        }, model, analysis);
            }),
            new AnalyzerAction.MemberReference(copies, (operation, analysis) => {
                if (operation is IInvocationOperation { SemanticModel: { } model } copy && Grows(copy.Type) && Receiver(copy) is { } source
                    && SkipConversions(source) is IInvocationOperation join && IsOneOf(join.TargetMethod, joins) && Argument(join, 0) is { } first && Argument(join, 1) is { } second
                    && (Accumulates(copy, SkipConversions(first)) ? (Held: first, Added: second) : Accumulates(copy, SkipConversions(second)) ? (Held: second, Added: first) : default)
                        is { Held: { } held, Added: { } added } && !IsCapturedAsSyntax(copy, host))
                    Report(copy, SkipConversions(held), added.Syntax, [], model, analysis);
            }),
        ];
    }
}
