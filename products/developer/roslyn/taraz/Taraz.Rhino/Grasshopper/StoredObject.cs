using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Grasshopper;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Harvest(OperationKind kind) : CompilationAnalyzer {
    private readonly ConcurrentBag<Diagnostic> _findings = [];
    private readonly ConcurrentBag<(ISymbol Member, Diagnostic Finding)> _exported = [];
    private readonly ConcurrentBag<ISymbol> _registered = [];
    private readonly ConcurrentBag<ISymbol?> _sources = [];
    private readonly ConcurrentBag<(ISymbol Source, ISymbol Member)> _supplied = [];
    private readonly ConcurrentBag<(ITypeSymbol Input, ITypeSymbol Output, Diagnostic Finding)> _pairs = [];

    internal override ImmutableArray<OperationKind> Kinds { get; } = [kind, OperationKind.Invocation];

    internal static bool Exported(ISymbol member)
        => ContainingSymbols(member).TakeWhile(static owner => owner is not INamespaceSymbol).All(static owner => owner.DeclaredAccessibility is Accessibility.Public);

    internal void Report(Diagnostic finding) => _findings.Add(finding);

    internal void Export(ISymbol member, Diagnostic finding) {
        if (Exported(member)) _exported.Add((member, finding));
    }

    internal void Pair(ITypeSymbol input, ITypeSymbol output, Diagnostic finding) => _pairs.Add((input, output, finding));

    internal void Register(ISymbol member) => _registered.Add(member);

    internal void Register(IEnumerable<IOperation> origins) {
        foreach (IOperation origin in origins) {
            if (Binding(origin) is { } bound and not ITypeParameterSymbol) _registered.Add(bound);
            else _sources.Add(Binding(origin) ?? TargetSymbol(origin) ?? Variable(origin));
        }
    }

    private static ISymbol? Binding(IOperation operation)
        => operation switch {
            ITypeOfOperation held => held.TypeOperand,
            IMethodReferenceOperation reference => reference.Method,
            _ => null,
        };

    private static ISymbol? Receiving(IOperation found, ISymbol container)
        => Iterate(found.Parent, static held => held.Parent).TakeWhile(static held => held is not IBlockOperation).Select(held => held switch {
            IReturnOperation => Iterate(held.Parent, static outer => outer.Parent).Select(static outer => outer switch {
                IAnonymousFunctionOperation function => function.Symbol,
                ILocalFunctionOperation function => function.Symbol,
                _ => null,
            }).FirstOrDefault(static function => function is not null) ?? AssociatedMember(container),
            IArgumentOperation { Parameter: { } parameter } when IsInSource(parameter) => parameter,
            IFieldInitializerOperation { InitializedFields: [var field, ..] } => field,
            IPropertyInitializerOperation { InitializedProperties: [var property, ..] } => property,
            IVariableDeclaratorOperation declarator => declarator.Symbol,
            ISimpleAssignmentOperation { Target: var target } => TargetSymbol(target) ?? Variable(target),
            _ => null,
        }).FirstOrDefault(static symbol => symbol is not null);

    internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
        if (Binding(found) is (INamedTypeSymbol { IsGenericType: true, IsUnboundGenericType: false } or IMethodSymbol { ContainingType.IsGenericType: true }) and var member
            && Receiving(found, analysis.ContainingSymbol) is { } source)
            _supplied.Add((source, member));
        if (found is IInvocationOperation { TargetMethod: { } called } && (called.IsGenericMethod || called.ContainingType is { IsGenericType: true })) {
            foreach ((ITypeParameterSymbol parameter, ITypeSymbol given) in Iterate(called.ContainingType, static owner => owner.ContainingType)
                .SelectMany(static owner => owner.TypeParameters.Zip(owner.TypeArguments, static (parameter, given) => (parameter, given)))
                .Concat(called.TypeParameters.Zip(called.TypeArguments, static (parameter, given) => (parameter, given))))
                if (given is INamedTypeSymbol { IsGenericType: true } && IsInSource(given)) _supplied.Add((parameter, given));
        }
    }

    internal override void End(CompilationAnalysisContext end) {
        ImmutableHashSet<ISymbol> registered = _registered.ToImmutableHashSet(DeclarationComparer.s_shared);
        ImmutableHashSet<ISymbol> sources = _sources.OfType<ISymbol>().ToImmutableHashSet(DeclarationComparer.s_shared);
        bool unresolved = _sources.Any(static source => source is null) || !sources.IsSubsetOf(_supplied.Select(static given => given.Source));
        foreach (Diagnostic finding in _findings
            .Concat(_exported.Where(held => !registered.Contains(held.Member)
                && !_supplied.Any(given => IsSame(given.Member, held.Member) && (unresolved || sources.Contains(given.Source)))).Select(static held => held.Finding))
            .Concat(_pairs.GroupBy(static pair => pair.Input, SymbolEqualityComparer.Default)
                .SelectMany(static inputs => inputs.GroupBy(static pair => pair.Output, SymbolEqualityComparer.Default))
                .Where(static same => same.Skip(1).Any()).SelectMany(static same => same.Select(static pair => pair.Finding))))
            end.ReportDiagnostic(finding);
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnstoredObjectRule() : CompilationStartAnalyzer(Descriptors.UnstoredObject) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        if (host.Table(static held => new GrasshopperSymbols(held)) is not { DocumentObject: { } stored, Reader: { } reader, Stores: [IMethodSymbol store, ..] } sdk) return [];

        Harvest hosts = new(OperationKind.TypeOf);
        bool AcceptsReader(ITypeSymbol type) => host.Compilation.ClassifyCommonConversion(reader, type) is { IsIdentity: true } or { IsImplicit: true, IsReference: true };

        return [
            new AnalyzerAction.CompilationEnd(() => hosts),
            new AnalyzerAction.MemberReference(sdk.Restorations, (found, analysis) => {
                if (found is not IInvocationOperation call || Argument(call, 0) is not { } type) return;
                DataFlow flow = host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                ImmutableArray<IOperation> origins = flow.ReachingDefinitions(type);
                hosts.Register(origins.SelectMany(origin => origin is IInvocationOperation made && IsOneOf(made.TargetMethod, sdk.Constructions)
                    && made.Instance is { } definition ? flow.ReachingDefinitions(definition) : [origin]));
                if (origins.Any(sdk.OpenType))
                    hosts.Report(Diagnostic.Create(Descriptors.UnstoredObject, type.Syntax.GetLocation(), type.Syntax));
            }),
            new AnalyzerAction.SymbolStart(start => {
                if (start.Symbol is not INamedTypeSymbol { TypeKind: TypeKind.Class, IsAbstract: false } made || !made.AllInterfaces.Any(face => IsSame(face, stored)))
                    return;

                ConcurrentBag<(IParameterSymbol Given, IParameterSymbol Received)> passed = [];
                ConcurrentBag<IMethodSymbol> incomplete = [];
                start.RegisterOperationBlockAction(body => {
                    if (body.OwningSymbol is not IMethodSymbol method || !IsSame(method.ContainingType, made)
                        || body.OperationBlocks.FirstOrDefault() is not { } block)
                        return;

                    if (method.MethodKind is MethodKind.Constructor && Root(block) is IConstructorBodyOperation { Initializer: { } initializer }
                        && initializer.DescendantsAndSelf().OfType<IInvocationOperation>().FirstOrDefault(static call
                            => call.TargetMethod.MethodKind is MethodKind.Constructor) is { } call) {
                        foreach ((IParameterSymbol given, IParameterSymbol received) in call.Arguments.SelectMany(argument
                            => argument.Parameter is { } received && AcceptsReader(received.Type)
                                ? argument.Value.DescendantsAndSelf().OfType<IParameterReferenceOperation>().Select(static read => read.Parameter)
                                    .Where(given => IsSame(given.ContainingSymbol, method) && AcceptsReader(given.Type)).Select(given => (given, received))
                                : []))
                            passed.Add((given, received));
                    }

                    if (method.IsOverride && OverriddenMembersAndSelf(method).Any(held => IsSame(held, store))) {
                        DataFlow flow = host.Flow(block, body.GetControlFlowGraph(block), body.CancellationToken);
                        bool Writes(IOperation operation)
                            => operation is IInvocationOperation { Instance.Syntax: BaseExpressionSyntax } save
                                && OverriddenMembersAndSelf(save.TargetMethod).Any(held => IsSame(held, store))
                                && Argument(save, 0) is { } writer && flow.ReachingDefinitions(writer) is { IsEmpty: false } origins
                                && origins.All(origin => IsSame(Variable(origin), method.Parameters[0]));

                        if (flow.Before(Root(block), Writes).FromEntry)
                            incomplete.Add(method);
                    }
                });
                start.RegisterSymbolEndAction(_ => {
                    ImmutableArray<IParameterSymbol> readers = [
                        .. made.InstanceConstructors.Where(held => held.Parameters is [{ Type: var type, RefKind: RefKind.None }] && AcceptsReader(type))
                            .Select(static held => held.Parameters[0]),
                    ];
                    bool bypasses = made.BaseType?.InstanceConstructors.Any(held => held.Parameters.Any(given => AcceptsReader(given.Type))) is true
                        && TraverseBreadthFirst<IParameterSymbol>(readers, held => passed.Where(step => IsSame(step.Given, held)).Select(static step => step.Received), SymbolEqualityComparer.Default)
                            .All(held => IsSame(held.ContainingType, made));
                    bool broken = readers.IsEmpty || bypasses || !incomplete.IsEmpty;
                    if (!broken && !made.IsGenericType) return;
                    Diagnostic finding = Diagnostic.Create(Descriptors.UnstoredObject, made.Locations[0], made.Name);
                    if (broken) hosts.Report(finding);
                    else hosts.Export(made, finding);
                });
            }),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CollapsedTreeRule() : CompilationStartAnalyzer(Descriptors.CollapsedTree) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> persistent = host.Members(
            "P:Grasshopper2.Parameters.IParameter.PersistentDataWeak", "P:Grasshopper2.Parameters.AbstractParameter.PersistentDataWeak",
            "P:Grasshopper2.Parameters.Parameter.PersistentDataWeak", "P:Grasshopper2.Parameters.Parameter`1.PersistentDataWeak",
            "P:Grasshopper2.Parameters.IParameter`1.PersistentData", "P:Grasshopper2.Parameters.Parameter`1.PersistentData");
        ImmutableArray<ISymbol> single = host.Members(
            "M:Grasshopper2.Data.Garden.TreeFromPears``1(System.Collections.Generic.IEnumerable{Grasshopper2.Data.Pear{``0}})",
            "M:Grasshopper2.Data.Garden.TreeFromList``1(System.Collections.Generic.IEnumerable{``0}," +
            "System.Collections.Generic.IEnumerable{Grasshopper2.Data.Meta.MetaData},System.Collections.Generic.IEnumerable{System.Boolean})",
            "M:Grasshopper2.Data.Garden.ITreeFromIPears(System.Collections.Generic.IEnumerable{Grasshopper2.Data.IPear})", "O:Grasshopper2.Data.Garden.ITreeFromList");
        ImmutableArray<string> trees = ["P:Grasshopper2.Data.ITree", "P:Grasshopper2.Data.Tree", "P:Grasshopper2.Data.Tree`1"];
        ImmutableArray<ISymbol> items = host.Members([.. trees.SelectMany(static tree => (string[])[$"{tree}.AllItems", $"{tree}.NonNullItems", $"{tree}.AllPears", $"{tree}.NonNullPears"])]);
        ImmutableArray<ISymbol> branches = host.Members([.. trees.SelectMany(static tree => (string[])[$"{tree}.PathCount", $"{tree}.Paths", $"{tree}.Twigs", $"{tree}.AllTwigs"])]);
        ImmutableArray<ISymbol> elementwise = host.Members(
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Select)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.AsEnumerable)}",
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToArray)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToList)}",
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Cast)}", $"O:{typeof(ImmutableArray).FullName}.{nameof(ImmutableArray.ToImmutableArray)}");

        return [new AnalyzerAction.MemberReference(persistent, (found, analysis) => {
            if (found is not IPropertyReferenceOperation { Instance: { } owner, Parent: ISimpleAssignmentOperation { Target: var target, Value: var value } } || target != found
                || Root(found).Descendants().Any(held => IsOneOf(TargetSymbol(held), branches)))
                return;

            DataFlow flow = host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            if (flow.ReachingDefinitions(value).OfType<IInvocationOperation>().FirstOrDefault(made => IsOneOf(made.TargetMethod, single) && Argument(made, 0) is { } given
                && flow.ReachingDefinitions(given, held => held is IInvocationOperation step && IsOneOf(step.TargetMethod, elementwise) ? Receiver(step) : null)
                    .Any(origin => origin is IPropertyReferenceOperation { Instance: { } tree, Property: var view } && IsOneOf(view, items)
                        && flow.ReachingDefinitions(tree).Any(source => source is IPropertyReferenceOperation { Instance: { } holder, Property: var read }
                            && IsOneOf(read, persistent) && flow.SameOrigin(owner, holder, static _ => false)))) is { } rebuilt)
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.CollapsedTree, NameLocation(rebuilt), rebuilt.TargetMethod.Name, found.Syntax));
        })];
    }
}
