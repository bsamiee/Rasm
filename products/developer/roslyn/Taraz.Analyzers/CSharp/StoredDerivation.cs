using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;
using Taraz.Analyzers.LanguageExt;

namespace Taraz.Analyzers.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StaleInitializerRule() : CompilationStartAnalyzer(Descriptors.StaleInitializer) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) => [new AnalyzerAction.CompilationEnd(() => new Copies(host))];

    private sealed class Copies(CompilationStart host) : CompilationAnalyzer {
        private readonly ConcurrentDictionary<ISymbol, byte> _changed = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentQueue<(ISymbol Member, IParameterSymbol Input, bool Whole, SyntaxReference Site)> _reads = new();

        internal override ImmutableArray<OperationKind> Kinds => [OperationKind.With, OperationKind.PropertyInitializer, OperationKind.FieldInitializer];

        internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
            foreach (ISymbol changed in Changed(found)) _changed.TryAdd(changed, 0);
            foreach ((ISymbol Member, IParameterSymbol Input, bool Whole, SyntaxReference Site) read in Read(found)) _reads.Enqueue(read);
        }

        internal override void End(CompilationAnalysisContext end) {
            ILookup<ISymbol, ISymbol> held = _reads.Where(static read => read.Whole && read.Member is IPropertySymbol { SetMethod: not null })
                .ToLookup(static ISymbol (read) => read.Input, static read => read.Member, SymbolEqualityComparer.Default);
            foreach ((ISymbol Member, ISymbol State, SyntaxReference Site) stale in _reads
                .SelectMany(read => States(read.Input, held).Where(state => Stale(state, read.Member)).Select(state => (read.Member, State: state, read.Site)))
                .GroupBy(static row => row.Member, SymbolEqualityComparer.Default)
                .Select(static member => member.OrderBy(static row => row.State.Name, StringComparer.Ordinal).First()))
                end.ReportDiagnostic(Reported(stale, held, host.Model(stale.Site.SyntaxTree), end.CancellationToken));
        }

        private bool Stale(ISymbol state, ISymbol member)
            => state is IPropertySymbol { SetMethod: not null } && !Same(state, member) && (Exposed(state) || _changed.ContainsKey(state.OriginalDefinition));

        private static IEnumerable<ISymbol> Changed(IOperation found)
            => found is IWithOperation { Initializer.Initializers: var changes }
                ? changes.OfType<ISimpleAssignmentOperation>().Select(static change
                    => change.Target).OfType<IMemberReferenceOperation>().Select(static target => target.Member.OriginalDefinition)
                : [];

        private static IEnumerable<(ISymbol Member, IParameterSymbol Input, bool Whole, SyntaxReference Site)> Read(IOperation found)
            => found is ISymbolInitializerOperation { Value: var value, Syntax: EqualsValueClauseSyntax clause } initializer
                && Initialized(initializer) is { IsStatic: false, ContainingType.IsRecord: true } member
                ? Inputs(value).Select(input => (member.OriginalDefinition, input, Same(Variable(Stripped(value)), input), clause.GetReference()))
                : [];

        private static IEnumerable<IParameterSymbol> Inputs(IOperation value)
            => value.DescendantsAndSelf().OfType<IParameterReferenceOperation>().Select(static read => read.Parameter)
                .Where(static input => input.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor }).Distinct<IParameterSymbol>(SymbolEqualityComparer.Default);

        private static ISymbol? Initialized(ISymbolInitializerOperation initializer)
            => initializer switch {
                IPropertyInitializerOperation { InitializedProperties: [var property] } => property,
                IFieldInitializerOperation { InitializedFields: [var field] } => field,
                _ => null,
            };

        private static IEnumerable<ISymbol> States(IParameterSymbol input, ILookup<ISymbol, ISymbol> held)
            => input.ContainingType.GetMembers(input.Name).Where(static member => member is IPropertySymbol or IFieldSymbol).Concat(held[input]);

        private static Diagnostic Reported((ISymbol Member, ISymbol State, SyntaxReference Site) stale,
            ILookup<ISymbol, ISymbol> held, SemanticModel model, CancellationToken token)
            => Descriptors.StaleInitializer.With(stale.Member.Locations[0], model,
                Recomputed(stale.Member, stale.Site, held, model, token), token, stale.Member.Name, stale.State.Name);

        private static ImmutableArray<Edit> Recomputed(ISymbol member, SyntaxReference site, ILookup<ISymbol, ISymbol> held, SemanticModel model, CancellationToken token)
            => member is IPropertySymbol { Type: { IsValueType: true } or { SpecialType: SpecialType.System_String } }
                && site.GetSyntax(token) is EqualsValueClauseSyntax {
                    Value: var value, Parent: PropertyDeclarationSyntax {
                        AccessorList.Accessors: [{ AttributeLists.Count: 0, Modifiers.Count: 0, Keyword.RawKind: (int)SyntaxKind.GetKeyword }],
                    } declaration
                }
                && model.GetOperation(value, token) is { } bound && RuntimeSymbols.Total(bound)
                && bound.DescendantsAndSelf().OfType<IParameterReferenceOperation>()
                    .Where(static read => read.Parameter.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor }).ToImmutableArray() is var inputs
                && inputs.SelectMany(read => States(read.Parameter, held).Where(state => !Same(state, member)).Take(1).Select(state => Edits.Replace(read.Syntax, $"{state}")))
                    .ToImmutableArray() is var reads
                && reads.Length == inputs.Length
                    ? [Edits.Replace(declaration,
                        $"{Location.Create(declaration.SyntaxTree, TextSpan.FromBounds(declaration.SpanStart, declaration.Identifier.Span.End))} => {value};"), .. reads]
                    : [];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StoredCollectionViewRule() : CompilationStartAnalyzer(Descriptors.StoredCollectionView) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Views views = host.Table(static held => new Views(held));
        ConcurrentDictionary<IParameterSymbol, bool> captured = new(SymbolEqualityComparer.Default);
        return [
            new AnalyzerAction.Operation([OperationKind.FieldInitializer, OperationKind.PropertyInitializer, OperationKind.SimpleAssignment], (operation, analysis) => {
                if (views.Stored(operation, analysis.ContainingSymbol) is ({ } stored, { } held)
                    && (held is not IParameterSymbol parameter || (parameter.ContainingType.IsRecord
                        ? !string.Equals(parameter.Name, stored.Name, StringComparison.Ordinal)
                        : captured.GetOrAdd(parameter, input => Kept(input, host, analysis.CancellationToken)))))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.StoredCollectionView, operation.Syntax.GetLocation(), stored.Name, held.Name));
            }),
        ];
    }

    private static ISymbol? Captured(IOperation value, INamedTypeSymbol owner)
        => Stripped(value) switch {
            IMemberReferenceOperation { Member: IFieldSymbol or IPropertySymbol, Member.IsStatic: false, Instance: null or IInstanceReferenceOperation } reference
                when Same(reference.Member.ContainingType, owner) => reference.Member,
            IParameterReferenceOperation { Parameter: { ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Constructor } constructor } parameter }
                when Same(constructor.ContainingType, owner)
                && constructor.DeclaringSyntaxReferences.Any(held
                    => owner.DeclaringSyntaxReferences.Any(type => type.SyntaxTree == held.SyntaxTree && type.Span == held.Span)) => parameter,
            _ => null,
        };

    private static bool Kept(IParameterSymbol parameter, CompilationStart host, CancellationToken token)
        => (from declaration in parameter.ContainingType.DeclaringSyntaxReferences
            let model = host.Model(declaration.SyntaxTree)
            from type in declaration.GetSyntax(token) is TypeDeclarationSyntax source ? [source] : Enumerable.Empty<TypeDeclarationSyntax>()
            from member in type.Members
            from name in member.DescendantNodes(static node =>
                node is not EqualsValueClauseSyntax { Parent: PropertyDeclarationSyntax or VariableDeclaratorSyntax { Parent.Parent: BaseFieldDeclarationSyntax } })
                .OfType<IdentifierNameSyntax>()
            where string.Equals(name.Identifier.ValueText, parameter.Name, StringComparison.Ordinal)
            select model.GetSymbolInfo(name, token).Symbol).Any(symbol => Same(symbol, parameter));

    private sealed class Views(CompilationStart host) {
        private static readonly ImmutableArray<string> s_copies = ["ToArray", "AsMemory", "AsSpan", "ToImmutableArray", "ToList", "ToSeq", "ToArr", "ToLst", "Strict"];

        private readonly ImmutableArray<INamedTypeSymbol> _memories = [.. host.Members("T:System.Memory`1", "T:System.ReadOnlyMemory`1").OfType<INamedTypeSymbol>()];

        private readonly ImmutableArray<IMethodSymbol> _copies = [
            .. new[] {
                typeof(Enumerable), typeof(ImmutableArray), typeof(ImmutableArray<>), typeof(ImmutableArray<>.Builder), typeof(List<>), typeof(Queue<>), typeof(Stack<>),
                typeof(ConcurrentBag<>), typeof(ConcurrentQueue<>), typeof(ConcurrentStack<>), typeof(BlockingCollection<>), typeof(ArraySegment<>),
            }.Select(host.Type)
                .Concat(host.Members(
                    "T:System.MemoryExtensions", "T:System.Runtime.InteropServices.CollectionsMarshal", "T:System.Span`1", "T:System.ReadOnlySpan`1", "T:System.Memory`1",
                    "T:System.ReadOnlyMemory`1").OfType<INamedTypeSymbol>())
                .SelectMany(static owner => Members(owner, s_copies)),
            .. host.Table(static held => new LanguageExtSymbols(held)).Methods(s_copies),
        ];

        internal (ISymbol? Stored, ISymbol? Held) Stored(IOperation operation, ISymbol container)
            => operation switch {
                IFieldInitializerOperation { InitializedFields: [{ IsStatic: false, IsConst: false, ContainingType: var owner } field], Value: var value }
                    => (field, Copied(value, owner)),
                IPropertyInitializerOperation { InitializedProperties: [{ IsStatic: false, ContainingType: var owner } property], Value: var value }
                    => (property, Copied(value, owner)),
                ISimpleAssignmentOperation { Target: var target, Value: var value }
                    when container is IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var owner }
                        && Captured(target, owner) is (IFieldSymbol or IPropertySymbol) and var stored
                    => (stored, Copied(value, owner)),
                _ => (null, null),
            };

        private ISymbol? Copied(IOperation value, INamedTypeSymbol owner)
            => Stripped(value) switch {
                IInvocationOperation call when Among(call.TargetMethod, _copies) && Receiver(call) is { } receiver => Captured(receiver, owner) ?? Copied(receiver, owner),
                ICollectionExpressionOperation { Elements: [ISpreadOperation { Operand: var spread }] } => Captured(spread, owner),
                IObjectCreationOperation { Type: { } created } memory when Among(created, _memories)
                    && memory.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0) is { Value: var source }
                    => Captured(source, owner) ?? Copied(source, owner),
                _ => null,
            };
    }
}
