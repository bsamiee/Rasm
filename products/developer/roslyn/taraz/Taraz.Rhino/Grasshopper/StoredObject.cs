using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Grasshopper;

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class StoredObjects(CompilationStart host, GrasshopperSymbols sdk, INamedTypeSymbol documentObject, INamedTypeSymbol reader, ISymbol store)
    : RegistrationAnalyzer(OperationKind.TypeOf) {
    internal override bool ReadsBlocks => true;

    protected override IEnumerable<RegistrationFact> Registrations(IInvocationOperation call, OperationAnalysisContext analysis)
        => IsOneOf(call.TargetMethod, sdk.TypeRegistrations) && Argument(call, 0) is { } type
            && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
            ? from origin in flow.ReachingDefinitions(type)
              from definition in origin is IInvocationOperation { Instance: { } generic } construction && IsOneOf(construction.TargetMethod, sdk.GenericConstructions)
                  ? flow.ReachingDefinitions(generic)
                  : [origin]
              select Registration(definition)
            : [];

    protected override IEnumerable<RegistrationFact> Facts(OperationBlockAnalysisContext block)
        => block is { OwningSymbol: IMethodSymbol { ContainingType: var type } method, OperationBlocks: [var body, ..] } && IsDocumentObject(type)
            ? method switch {
                { MethodKind: MethodKind.Constructor } when Root(body) is IConstructorBodyOperation { Initializer: { } initializer }
                    => from call in initializer.DescendantsAndSelf().OfType<IInvocationOperation>().Where(static call => call.TargetMethod.MethodKind is MethodKind.Constructor).Take(1)
                       from parameter in call.TargetMethod.Parameters
                       where AcceptsReader(parameter.Type)
                       from argument in call.Arguments.Where(argument => IsSame(argument.Parameter, parameter))
                       from read in argument.Value.DescendantsAndSelf().OfType<IParameterReferenceOperation>()
                       where IsSame(read.Parameter.ContainingSymbol, method) && AcceptsReader(read.Parameter.Type)
                       select new RegistrationFact.ReaderArgument(read.Parameter, parameter),
                { IsOverride: true } when IsStore(method) && host.Flow(body, block.GetControlFlowGraph(body), block.CancellationToken) is var flow
                    && flow.Before(Root(body), operation => operation is IInvocationOperation { Instance.Syntax: BaseExpressionSyntax } call && IsStore(call.TargetMethod)
                        && Argument(call, 0) is { } writer && flow.ReachingDefinitions(writer) is { IsEmpty: false } origins
                        && origins.All(origin => IsSame(Variable(origin), method.Parameters[0]))).FromEntry => [new RegistrationFact.IncompleteStore(type)],
                _ => [],
            }
            : [];

    protected override IEnumerable<Diagnostic> Find(ImmutableArray<RegistrationFact> facts, Func<ISymbol, bool> isRegistered, CompilationAnalysisContext end) {
        ILookup<ISymbol, IParameterSymbol> readerArguments = facts.OfType<RegistrationFact.ReaderArgument>()
            .ToLookup(static ISymbol (fact) => fact.Reader, static fact => fact.Parameter, SymbolEqualityComparer.Default);
        ImmutableHashSet<ISymbol> incomplete = [with(SymbolEqualityComparer.Default), .. facts.OfType<RegistrationFact.IncompleteStore>().Select(static fact => fact.Type)];
        return from type in CallGraph.Types(end.Compilation.Assembly.GlobalNamespace)
               where type is { TypeKind: TypeKind.Class, IsAbstract: false } && IsDocumentObject(type)
               let readers = type.InstanceConstructors.Where(constructor => constructor.Parameters is [{ Type: var accepted, RefKind: RefKind.None }] && AcceptsReader(accepted))
                   .Select(static constructor => constructor.Parameters[0]).ToImmutableArray()
               where readers.IsEmpty || incomplete.Contains(type) || (type.IsGenericType && IsPublic(type) && !isRegistered(type))
                   || (type.BaseType?.InstanceConstructors.Any(constructor => constructor.Parameters.Any(parameter => AcceptsReader(parameter.Type))) is true
                       && TraverseBreadthFirst<IParameterSymbol>(readers, parameter => readerArguments[parameter], SymbolEqualityComparer.Default)
                           .All(parameter => IsSame(parameter.ContainingType, type)))
               select Diagnostic.Create(Descriptors.UnstoredObject, type.Locations[0], type.Name);
    }

    private bool IsDocumentObject(INamedTypeSymbol type) => type.AllInterfaces.Any(contract => IsSame(contract, documentObject));

    private bool IsStore(IMethodSymbol method) => OverriddenMembersAndSelf(method).Any(member => IsSame(member, store));

    private bool AcceptsReader(ITypeSymbol type) => host.Compilation.ClassifyCommonConversion(reader, type) is { IsIdentity: true } or { IsImplicit: true, IsReference: true };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnstoredObjectRule() : CompilationStartAnalyzer(Descriptors.UnstoredObject) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static host => new GrasshopperSymbols(host)) is { DocumentObject: { } documentObject, Reader: { } reader, Stores: [var store, ..] } sdk ? [
            new AnalyzerAction.CompilationEnd(() => new StoredObjects(host, sdk, documentObject, reader, store)),
            new AnalyzerAction.MemberReference(sdk.TypeRegistrations, (operation, analysis) => operation is IInvocationOperation call && Argument(call, 0) is { } type
                && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(type).Any(sdk.IsOpenType)
                    ? [Diagnostic.Create(Descriptors.UnstoredObject, type.Syntax.GetLocation(), type.Syntax)]
                    : []),
        ] : [];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CollapsedTreeRule() : CompilationStartAnalyzer(Descriptors.CollapsedTree) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> persistentData = host.Members(
            "P:Grasshopper2.Parameters.IParameter.PersistentDataWeak", "P:Grasshopper2.Parameters.AbstractParameter.PersistentDataWeak",
            "P:Grasshopper2.Parameters.Parameter.PersistentDataWeak", "P:Grasshopper2.Parameters.Parameter`1.PersistentDataWeak",
            "P:Grasshopper2.Parameters.IParameter`1.PersistentData", "P:Grasshopper2.Parameters.Parameter`1.PersistentData");
        if (persistentData.IsEmpty) return [];

        ImmutableArray<ISymbol> singlePathTrees = host.Members(
            "M:Grasshopper2.Data.Garden.TreeFromPears``1(System.Collections.Generic.IEnumerable{Grasshopper2.Data.Pear{``0}})",
            "M:Grasshopper2.Data.Garden.TreeFromList``1(System.Collections.Generic.IEnumerable{``0}," +
            "System.Collections.Generic.IEnumerable{Grasshopper2.Data.Meta.MetaData},System.Collections.Generic.IEnumerable{System.Boolean})",
            "M:Grasshopper2.Data.Garden.ITreeFromIPears(System.Collections.Generic.IEnumerable{Grasshopper2.Data.IPear})", "O:Grasshopper2.Data.Garden.ITreeFromList");
        ImmutableArray<ISymbol> elementSteps = host.Members(
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Select)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.AsEnumerable)}",
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToArray)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToList)}",
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Cast)}", $"O:{typeof(ImmutableArray).FullName}.{nameof(ImmutableArray.ToImmutableArray)}");
        ImmutableArray<ISymbol> items = TreeProperties("AllItems", "NonNullItems", "AllPears", "NonNullPears");
        ImmutableArray<ISymbol> branches = TreeProperties("PathCount", "Paths", "Twigs", "AllTwigs");
        return [
            new AnalyzerAction.MemberReference(persistentData, (operation, analysis)
                => operation is IPropertyReferenceOperation { Instance: { } parameter, Parent: ISimpleAssignmentOperation { Target: var target, Value: var value } } && target == operation
                && !Root(operation).Descendants().Any(part => IsOneOf(TargetSymbol(part), branches))
                && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && flow.ReachingDefinitions(value).OfType<IInvocationOperation>().FirstOrDefault(call => IsOneOf(call.TargetMethod, singlePathTrees) && Argument(call, 0) is { } list
                    && flow.ReachingDefinitions(list, step => step is IInvocationOperation query && IsOneOf(query.TargetMethod, elementSteps) ? Receiver(query) : null)
                        .Any(origin => origin is IPropertyReferenceOperation { Instance: { } tree, Property: var property } && IsOneOf(property, items)
                            && flow.ReachingDefinitions(tree).Any(source => source is IPropertyReferenceOperation { Instance: { } owner, Property: var data }
                                && IsOneOf(data, persistentData) && flow.SameOrigin(parameter, owner, static _ => false)))) is { } rebuilt
                    ? [Diagnostic.Create(Descriptors.CollapsedTree, NameLocation(rebuilt), rebuilt.TargetMethod.Name, operation.Syntax)]
                    : []),
        ];

        ImmutableArray<ISymbol> TreeProperties(params string[] names)
            => host.Members([
                .. names.Select(static name => $"P:Grasshopper2.Data.ITree.{name}"), .. names.Select(static name => $"P:Grasshopper2.Data.Tree.{name}"),
                .. names.Select(static name => $"P:Grasshopper2.Data.Tree`1.{name}"),
            ]);
    }
}
