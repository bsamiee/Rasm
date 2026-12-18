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
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        ImmutableArray<ISymbol> binds = host.Members("O:LanguageExt.Trampoline`1.Bind");
        ImmutableArray<ISymbol> maps = host.Members("O:LanguageExt.Trampoline`1.Map", "O:LanguageExt.Trampoline`1.Select", "O:LanguageExt.Trampoline`1.SelectMany");
        ImmutableArray<ISymbol> pures = host.Members("O:LanguageExt.Trampoline.Pure");
        bool TraversesSeqInIO(IInvocationOperation call)
            => IsSame(Receiver(call)?.Type, package.Seq)
            && (IsSame(call.Type, package.IO) || (call.Type is INamedTypeSymbol { TypeArguments: [var effect, _] } result
                && IsSame(result, package.Kind) && IsSame(effect, package.IOModule)));
        bool GrowsStack(IInvocationOperation call, CancellationToken token)
            => (IsOneOf(call.TargetMethod, maps) || (IsOneOf(call.TargetMethod, binds) && Argument(call, 0) is { } next && Lambda(next) is { Body: var body }
                && SingleOperation(body) is IInvocationOperation last && IsOneOf(last.TargetMethod, pures)))
            && ContainingSymbols(call.SemanticModel?.GetEnclosingSymbol(call.Syntax.SpanStart, token)).OfType<IMethodSymbol>()
                .Where(method => method.MethodKind is not MethodKind.AnonymousFunction && IsSame(method.ReturnType, package.Trampoline)).ToImmutableArray() is { IsEmpty: false } recursive
            && call.Instance is { } step && step.DescendantsAndSelf().OfType<IInvocationOperation>().Any(inner => IsOneOf(inner.TargetMethod, recursive));
        string? Replacement(IInvocationOperation call, CancellationToken token)
            => IsSame(call.TargetMethod.ContainingType, package.Trampoline) switch {
                true when GrowsStack(call, token) => "return `Trampoline.More` from `Bind`, which unwinds each step on the heap",
                false when TraversesSeqInIO(call) => "use an ordered, linear traversal that shares one `IO` environment",
                _ => null,
            };
        return [
            new AnalyzerAction.MemberReference([.. package.Methods("TraverseM"), .. binds, .. maps], (operation, analysis) =>
                operation is IInvocationOperation call && Replacement(call, analysis.CancellationToken) is { } replacement
                    ? [
                        Diagnostic.Create(
                            Descriptors.QuadraticTraversal, NameLocation(call), (call.Syntax as InvocationExpressionSyntax)?.Expression ?? call.Syntax, replacement),
                    ]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SeqSpreadRule() : CompilationStartAnalyzer(Descriptors.SeqSpread) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        ImmutableArray<INamedTypeSymbol> sequences = [
            .. new[] { package.Seq, host.Type(typeof(ImmutableArray<>)), host.Type(typeof(List<>)) }.OfType<INamedTypeSymbol>(),
        ];
        ImmutableArray<ISymbol> joins = host.Members(
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Concat)}",
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Append)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Prepend)}");
        ImmutableArray<ISymbol> copies = host.Members(
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToArray)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToList)}",
            $"O:{typeof(ImmutableArray).FullName}.{nameof(ImmutableArray.ToImmutableArray)}");
        bool IsSequence(ITypeSymbol? type) => type is IArrayTypeSymbol || IsOneOf(type, sequences);
        static bool IsSameType(ITypeSymbol? type, ITypeSymbol? other) => type is not null && SymbolEqualityComparer.Default.Equals(type, other);
        static ITypeSymbol? LastElementType(ITypeSymbol? type)
            => type switch {
                IArrayTypeSymbol { ElementType: var element } => element,
                INamedTypeSymbol { TypeArguments: [.., var element] } => element,
                _ => null,
            };
        static IOperation? EnclosingStep(IOperation copy)
            => FirstAncestor<IOperation>(copy, static ancestor => ancestor is IAnonymousFunctionOperation { Symbol.Parameters.Length: > 1 } or ILoopOperation);
        static bool IsFoldState(IOperation copy, IParameterSymbol state)
            => EnclosingStep(copy) is IAnonymousFunctionOperation folder && IsSame(state.ContainingSymbol, folder.Symbol)
            && ExplicitParent(folder) is IDelegateCreationOperation creation && ExplicitParent(creation) is IArgumentOperation {
                Parameter.OriginalDefinition.Type: INamedTypeSymbol { DelegateInvokeMethod: { Parameters: var inputs, ReturnType: var output } },
                Parent: IInvocationOperation { TargetMethod.OriginalDefinition: { ContainingType: var owner } fold },
            }
            && inputs.Length > state.Ordinal && inputs[state.Ordinal].Type is var stateType && (IsSameType(output, stateType) || IsSameType(LastElementType(output), stateType))
            && fold.Parameters.Select(static parameter => parameter.Type).Append(owner).Append(owner.ExtensionParameter?.Type).Select(LastElementType)
                .Any(element => inputs.Any(input => input.Ordinal != state.Ordinal && IsSameType(input.Type, element)));
        static bool IsLoopState(IOperation copy, ILocalSymbol state)
            => EnclosingStep(copy) is ILoopOperation loop && state.DeclaringSyntaxReferences is [var declaration] && !loop.Syntax.Span.Contains(declaration.Span)
            && Iterate(ExplicitParent(copy), static parent => parent is IConditionalOperation or ISwitchExpressionArmOperation or ISwitchExpressionOperation ? ExplicitParent(parent) : null)
                .LastOrDefault() is ISimpleAssignmentOperation { Target: ILocalReferenceOperation { Local: var target } } && IsSame(target, state);
        static bool IsStoredIn(IOperation copy, ISymbol member)
            => ExplicitParent(copy) switch {
                ISimpleAssignmentOperation { Target: IMemberReferenceOperation { Member: var target } } => IsSame(target, member),
                IArgumentOperation { Parameter.Name: var name, Parent: IObjectCreationOperation { Type: { IsRecord: true } record } }
                    => IsSame(record, member.ContainingType) && string.Equals(name, member.Name, StringComparison.Ordinal),
                ITupleOperation { Elements: var values } => member is IFieldSymbol { CorrespondingTupleField: { } field, ContainingType.TupleElements: var elements }
                    && values.Zip(elements, (value, element) => SkipConversions(value) == copy && SymbolEqualityComparer.Default.Equals(element.CorrespondingTupleField, field))
                        .Contains(value: true),
                _ => false,
            };
        static bool Accumulates(IOperation copy, IOperation source)
            => IsSameType(source.Type, copy.Type) && source switch {
                IParameterReferenceOperation { Parameter: var state } => IsFoldState(copy, state),
                ILocalReferenceOperation { Local: var state } => IsLoopState(copy, state),
                IMemberReferenceOperation { Instance: { } instance, Member: var member } => SkipConversions(instance) is IParameterReferenceOperation { Parameter: var state }
                    && IsFoldState(copy, state) && IsStoredIn(copy, member),
                _ => false,
            };
        Diagnostic Finding(IOperation copy, IOperation source, IOperation added, ImmutableArray<Edit> edits, SemanticModel model, CancellationToken token)
            => Descriptors.SeqSpread.With(
                copy.Syntax.GetLocation(), model, edits, token, copy.Syntax, SkipConversions(source).Syntax, added.Syntax,
                IsSame(copy.Type, package.Seq) ? "write `Add` or `Cons`" : "collect each part and assemble them once after the last step");
        return [
            new AnalyzerAction.Operation([OperationKind.CollectionExpression], (operation, analysis) =>
                operation is ICollectionExpressionOperation { SemanticModel: { } model, Elements: [var first, .., var last] elements } collection && IsSequence(collection.Type)
                && new[] { first, last }.OfType<ISpreadOperation>().FirstOrDefault(spread => Accumulates(collection, SkipConversions(spread.Operand))) is { Operand: var source } copied
                && !IsCapturedAsSyntax(collection, host) && elements.Remove(copied) is var added
                    ? [
                        Finding(collection, source, added[0], (first == copied, package.Add, package.Cons, added) switch {
                            _ when !IsSame(collection.Type, package.Seq) || added.Any(static element => element is ISpreadOperation) => [],
                            (true, { } add, _, _) => [Edits.Replace(collection.Syntax, $"{source}.{add}({added:).Add(})")],
                            (false, _, { } cons, [var item]) => [Edits.Replace(collection.Syntax, $"{item}.{cons}({source})")],
                            _ => [],
                        }, model, analysis.CancellationToken),
                    ]
                    : []),
            new AnalyzerAction.MemberReference(copies, (operation, analysis) =>
                operation is IInvocationOperation { SemanticModel: { } model } copy && IsSequence(copy.Type) && Receiver(copy) is { } receiver
                && SkipConversions(receiver) is IInvocationOperation join && IsOneOf(join.TargetMethod, joins) && Argument(join, 0) is { } first && Argument(join, 1) is { } second
                && !IsCapturedAsSyntax(copy, host)
                    ? new[] { (Source: first, Added: second), (Source: second, Added: first) }.Where(side => Accumulates(copy, SkipConversions(side.Source))).Take(1)
                        .Select(side => Finding(copy, side.Source, side.Added, [], model, analysis.CancellationToken))
                    : []),
        ];
    }
}
