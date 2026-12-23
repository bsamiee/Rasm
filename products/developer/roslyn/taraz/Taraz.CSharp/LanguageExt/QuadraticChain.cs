using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.LanguageExt;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class QuadraticTraversalRule() : CompilationStartAnalyzer(Descriptors.QuadraticTraversal) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Prelude is null) return [];

        INamedTypeSymbol? trampoline = host.Type("T:LanguageExt.Trampoline`1");
        INamedTypeSymbol? seqModule = host.Type("T:LanguageExt.Seq");
        ImmutableArray<ISymbol> traversals = host.Members("O:LanguageExt.Seq`1.TraverseM", "O:LanguageExt.TraversableExtensions.TraverseM", "O:LanguageExt.Traits.Traversable.traverseM");
        ImmutableArray<ISymbol> binds = host.Members("O:LanguageExt.Trampoline`1.Bind", "O:LanguageExt.Trampoline.Bind");
        ImmutableArray<ISymbol> maps = host.Members("O:LanguageExt.Trampoline`1.Map", "O:LanguageExt.Trampoline`1.Select", "O:LanguageExt.Trampoline`1.SelectMany");
        ImmutableArray<ISymbol> pures = host.Members("O:LanguageExt.Trampoline.Pure");
        bool IsSeq(ITypeSymbol? type)
            => IsSame(type, package.Seq)
            || (type is INamedTypeSymbol { TypeArguments: [var carrier, _] } && IsSame(type, package.Kind) && IsSame(carrier, seqModule));
        bool TraversesSeqInIO(IInvocationOperation call)
            => (call.Instance is null && !call.TargetMethod.IsExtensionMethod ? Argument(call, 1) : Receiver(call)) is { } collection
            && IsSeq(collection.Type)
            && (IsSame(call.Type, package.IO) || (call.Type is INamedTypeSymbol { TypeArguments: [var effect, _] } result
                && IsSame(result, package.Kind) && IsSame(effect, package.IOModule)));
        bool GrowsStack(IInvocationOperation call, ISymbol caller)
            => (IsOneOf(call.TargetMethod, maps)
                || (IsOneOf(call.TargetMethod, binds) && (call.Instance is null ? Argument(call, 1) : Argument(call, 0)) is { } next
                    && Lambda(next) is { Body: var body } && SingleOperation(body) is IInvocationOperation last && IsOneOf(last.TargetMethod, pures)))
            && ContainingSymbols(caller).OfType<IMethodSymbol>()
                .Where(method => method.MethodKind is not MethodKind.AnonymousFunction && IsSame(method.ReturnType, trampoline)).ToImmutableArray() is { IsEmpty: false } recursive
            && Receiver(call) is { } step && step.DescendantsAndSelf().OfType<IInvocationOperation>().Any(inner => IsOneOf(inner.TargetMethod, recursive));
        static Diagnostic Report(IInvocationOperation call, string replacement)
            => Diagnostic.Create(Descriptors.QuadraticTraversal, NameLocation(call), (call.Syntax as InvocationExpressionSyntax)?.Expression ?? call.Syntax, replacement);
        return [
            new AnalyzerAction.MemberReference(traversals, (operation, _)
                => operation is IInvocationOperation call && TraversesSeqInIO(call)
                    ? [Report(call, "use an ordered, linear traversal that shares one `IO` environment")]
                    : []),
            new AnalyzerAction.MemberReference([.. binds, .. maps], (operation, analysis)
                => operation is IInvocationOperation call && GrowsStack(call, CallGraph.Caller(call, analysis))
                    ? [Report(call, "return `Trampoline.More` from `Bind`, which unwinds each step on the heap")]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SeqSpreadRule() : CompilationStartAnalyzer(Descriptors.SeqSpread) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        IMethodSymbol? add = package.Seq is null ? null : host.Members("M:LanguageExt.Seq`1.Add(`0)").OfType<IMethodSymbol>().FirstOrDefault();
        IMethodSymbol? cons = package.Seq is null ? null : host.Members("M:LanguageExt.Prelude.Cons``1(``0,LanguageExt.Seq{``0})").OfType<IMethodSymbol>().FirstOrDefault();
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
            && DeclaredOperations.DelegateArgument(folder) is {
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
        ImmutableArray<Edit> SpreadEdits(ICollectionExpressionOperation collection, ISpreadOperation copied, ImmutableArray<IOperation> added)
            => !IsSame(collection.Type, package.Seq) || added.Any(static element => element is ISpreadOperation) ? []
            : copied == collection.Elements[0] && add is not null ? [Edits.Replace(collection.Syntax, $"{copied.Operand}.{add}({added:).Add(})")]
            : copied == collection.Elements[^1] && cons is not null && added is [var item] ? [Edits.Replace(collection.Syntax, $"{item}.{cons}({copied.Operand})")]
            : [];
        Diagnostic Finding(IOperation copy, IOperation source, IOperation added, ImmutableArray<Edit> edits, SemanticModel model, CancellationToken token)
            => Descriptors.SeqSpread.With(
                copy.Syntax.GetLocation(), model, edits, token, copy.Syntax, SkipConversions(source).Syntax, added.Syntax,
                IsSame(copy.Type, package.Seq) ? "write `Add` or `Cons`" : "collect each part and assemble them once after the last step");
        return [
            new AnalyzerAction.Operation([OperationKind.CollectionExpression], (operation, analysis) =>
                operation is ICollectionExpressionOperation { SemanticModel: { } model, Elements: { Length: > 1 } elements } collection && IsSequence(collection.Type)
                && elements.OfType<ISpreadOperation>().FirstOrDefault(spread => Accumulates(collection, SkipConversions(spread.Operand))) is { Operand: var source } copied
                && !IsCapturedAsSyntax(collection, host) && elements.Remove(copied) is var added
                    ? [Finding(collection, source, added[0], SpreadEdits(collection, copied, added), model, analysis.CancellationToken)]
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
