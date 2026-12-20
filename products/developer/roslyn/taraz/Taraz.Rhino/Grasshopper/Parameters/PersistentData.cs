using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Grasshopper.Parameters;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CollapsedTreeRule() : CompilationStartAnalyzer(Descriptors.CollapsedTree) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> persistentData = host.Members(
            "P:Grasshopper2.Parameters.IParameter.PersistentDataWeak", "P:Grasshopper2.Parameters.AbstractParameter.PersistentDataWeak",
            "P:Grasshopper2.Parameters.Parameter.PersistentDataWeak", "P:Grasshopper2.Parameters.Parameter`1.PersistentDataWeak",
            "P:Grasshopper2.Parameters.IParameter`1.PersistentData", "P:Grasshopper2.Parameters.Parameter`1.PersistentData");
        if (persistentData.IsEmpty) return [];

        GrasshopperSymbols sdk = host.Table(static start => new GrasshopperSymbols(start));
        INamedTypeSymbol? path = host.Type("T:Grasshopper2.Data.Path");
        ImmutableArray<IMethodSymbol> singlePathTrees = GetMethods(host.Type("T:Grasshopper2.Data.Garden"), "TreeFromPears", "TreeFromList", "ITreeFromIPears", "ITreeFromList")
            .RemoveAll(method => method.Parameters.Any(parameter => IsSame(parameter.Type, path)));
        ImmutableArray<ISymbol> elementSteps = host.Members(
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Select)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.AsEnumerable)}",
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToArray)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToList)}",
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Cast)}", $"O:{typeof(ImmutableArray).FullName}.{nameof(ImmutableArray.ToImmutableArray)}");
        ImmutableArray<ISymbol> items = sdk.TreeProperties("AllItems", "NonNullItems", "AllPears", "NonNullPears");
        ImmutableArray<ISymbol> branches = sdk.TreeProperties("PathCount", "Paths", "Twigs", "AllTwigs");
        return [
            new AnalyzerAction.MemberReference(persistentData, (operation, analysis)
                => operation is IPropertyReferenceOperation { Instance: { } parameter, Parent: ISimpleAssignmentOperation { Target: var target, Value: var value } } && target == operation
                && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && flow.ReachingDefinitions(value).OfType<IInvocationOperation>().FirstOrDefault(call => IsOneOf(call.TargetMethod, singlePathTrees) && Argument(call, 0) is { } list
                    && flow.ReachingDefinitions(list, step => step is IInvocationOperation query && IsOneOf(query.TargetMethod, elementSteps) ? Receiver(query) : null)
                        .Any(origin => FromParameter(origin, items, parameter, flow))
                    && flow.Before(call, step => FromParameter(step, branches, parameter, flow)).Nearest.IsEmpty) is { } rebuilt
                    ? [Diagnostic.Create(Descriptors.CollapsedTree, NameLocation(rebuilt), rebuilt.TargetMethod.Name, operation.Syntax)]
                    : []),
        ];

        bool FromParameter(IOperation operation, ImmutableArray<ISymbol> members, IOperation parameter, DataFlow flow)
            => operation is IPropertyReferenceOperation { Instance: { } tree, Property: var property } && IsOneOf(property, members)
            && flow.ReachingDefinitions(tree).Any(source => source is IPropertyReferenceOperation { Instance: { } owner, Property: var data }
                && IsOneOf(data, persistentData) && flow.SameOrigin(parameter, owner, static _ => false));
    }
}
