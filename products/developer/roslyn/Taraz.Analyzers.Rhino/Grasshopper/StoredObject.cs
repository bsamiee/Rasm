using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino.Grasshopper;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Harvest(OperationKind kind) : CompilationAnalyzer {
    private readonly ConcurrentBag<ISymbol?> _registered = [];
    private readonly ConcurrentDictionary<ISymbol, byte> _factories = new(DeclarationComparer.s_shared);
    private readonly ConcurrentBag<(ISymbol Member, Diagnostic Finding)> _exported = [];

    internal override ImmutableArray<OperationKind> Kinds { get; } = [kind];

    internal void Export(ISymbol member, Diagnostic finding) {
        if (Containers(member).TakeWhile(static owner => owner is not INamespaceSymbol).All(static owner => owner.DeclaredAccessibility is Accessibility.Public))
            _exported.Add((member, finding));
    }

    internal void Register(IEnumerable<IOperation> origins) {
        foreach (IOperation origin in origins) _registered.Add(Binding(origin));
    }

    private static ISymbol? Binding(IOperation operation)
        => operation switch {
            ITypeOfOperation held => held.TypeOperand,
            IMethodReferenceOperation reference => reference.Method,
            _ => null,
        };

    internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
        if (Binding(found) is (INamedTypeSymbol { IsGenericType: true, IsUnboundGenericType: false } or IMethodSymbol { ContainingType.IsGenericType: true }) and var member
            && Chain(found.Parent, static held => held.Parent).FirstOrDefault(static held => held is not (IConversionOperation or IDelegateCreationOperation
                or ISwitchExpressionArmOperation or ISwitchExpressionOperation or IConditionalOperation or IParenthesizedOperation)) is IReturnOperation)
            _factories.TryAdd(member, 0);
    }

    internal override void End(CompilationAnalysisContext end) {
        if (_exported.IsEmpty) return;
        ImmutableHashSet<ISymbol> direct = _registered.OfType<ISymbol>().ToImmutableHashSet(DeclarationComparer.s_shared);
        bool indirect = _registered.Any(static held => held is null);
        foreach ((ISymbol member, Diagnostic finding) in _exported)
            if (!direct.Contains(member) && !(indirect && _factories.ContainsKey(member))) end.ReportDiagnostic(finding);
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnstoredObjectRule() : CompilationStartAnalyzer(Descriptors.UnstoredObject) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        if (host.Table(static held => new GrasshopperSymbols(held)) is not { DocumentObject: { } stored, Reader: { } reader, Stores: [IMethodSymbol store, ..] } sdk) return [];

        Harvest hosts = new(OperationKind.TypeOf);
        return [
            new AnalyzerAction.CompilationEnd(() => hosts),
            new AnalyzerAction.MemberReference(sdk.Restorations, (found, analysis) => {
                if (found is not IInvocationOperation call || Argument(call, 0) is not { } type) return;
                DataFlow flow = host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                ImmutableArray<IOperation> origins = flow.ReachingDefinitions(type);
                hosts.Register(origins.SelectMany(origin => origin is IInvocationOperation made && Among(made.TargetMethod, sdk.Constructions)
                    && made.Instance is { } definition ? flow.ReachingDefinitions(definition) : [origin]));
                if (origins.Any(sdk.OpenType))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.UnstoredObject, type.Syntax.GetLocation(), type.Syntax));
            }),
            new AnalyzerAction.SymbolStart(start => {
                if (start.Symbol is not INamedTypeSymbol { TypeKind: TypeKind.Class, IsAbstract: false } made || !made.AllInterfaces.Any(face => Same(face, stored)))
                    return;

                bool AcceptsReader(ITypeSymbol type)
                    => ((CSharpCompilation)host.Compilation).ClassifyConversion(reader, type) is { IsIdentity: true } or { IsImplicit: true, IsReference: true };

                ConcurrentDictionary<ISymbol, IMethodSymbol> chained = new(SymbolEqualityComparer.Default);
                ConcurrentBag<IMethodSymbol> incomplete = [];
                start.RegisterOperationBlockAction(body => {
                    if (body.OwningSymbol is not IMethodSymbol method || !Same(method.ContainingType, made)
                        || body.OperationBlocks.FirstOrDefault() is not { } block)
                        return;

                    if (method.MethodKind is MethodKind.Constructor && method.Parameters.Any(parameter => AcceptsReader(parameter.Type))
                        && Root(block) is IConstructorBodyOperation { Initializer: { } initializer }
                        && initializer.DescendantsAndSelf().OfType<IInvocationOperation>().FirstOrDefault(static call
                            => call.TargetMethod.MethodKind is MethodKind.Constructor) is { } call
                        && call.Arguments.Any(argument => argument.Parameter is { Type: var type } && AcceptsReader(type)
                            && Chain(argument.Value, static value
                                => value is IConversionOperation { OperatorMethod: null, Conversion.IsReference: true, Operand: var operand } ? operand : null)
                                .Last() is IParameterReferenceOperation { Parameter: var supplied }
                            && AcceptsReader(supplied.Type) && Same(supplied.ContainingSymbol, method)))
                        chained.TryAdd(Declaration(method), call.TargetMethod);

                    if (method.IsOverride && Overridden(method).Any(held => Same(held, store))) {
                        DataFlow flow = host.Flow(block, body.GetControlFlowGraph(block), body.CancellationToken);
                        bool Writes(IOperation operation)
                            => operation is IInvocationOperation { Instance.Syntax: BaseExpressionSyntax } save
                                && Overridden(save.TargetMethod).Any(held => Same(held, store))
                                && Argument(save, 0) is { } writer && flow.ReachingDefinitions(writer) is { IsEmpty: false } origins
                                && origins.All(origin => Same(Variable(origin), method.Parameters[0]));

                        if (flow.Before(Root(block), Writes).FromEntry)
                            incomplete.Add(method);
                    }
                });
                start.RegisterSymbolEndAction(end => {
                    ImmutableArray<IMethodSymbol> constructors =
                        [.. made.InstanceConstructors.Where(held => held.Parameters is [{ Type: var type, RefKind: RefKind.None }] && AcceptsReader(type))];
                    bool bypasses = made.BaseType?.InstanceConstructors.Any(held => held.Parameters.Any(given => AcceptsReader(given.Type))) is true
                        && Reached<IMethodSymbol>(constructors, held
                            => chained.TryGetValue(Declaration(held), out IMethodSymbol? next) ? [next] : [], SymbolEqualityComparer.Default)
                            .All(held => Same(held.ContainingType, made));
                    bool broken = constructors.IsEmpty || bypasses || !incomplete.IsEmpty;
                    if (!broken && !made.IsGenericType) return;
                    Diagnostic finding = Diagnostic.Create(Descriptors.UnstoredObject, made.Locations[0], made.Name);
                    if (broken) end.ReportDiagnostic(finding);
                    else hosts.Export(made, finding);
                });
            }),
        ];
    }
}
