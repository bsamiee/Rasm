using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record IdentityUse(ISymbol Source, ISymbol? Passed, IPropertyReferenceOperation? Read = null);

internal sealed class PlugInCreation(CompilationStart host, RhinoCommonSymbols sdk, INamedTypeSymbol plugIn)
    : ScopeAnalyzer<IdentityUse, CompilationAnalysisContext> {
    private readonly ImmutableArray<ISymbol> _identity = host.Members("P:Rhino.PlugIns.PlugIn.Id", "P:Rhino.PlugIns.PlugIn.Name",
        "P:Rhino.PlugIns.PlugIn.Version", "P:Rhino.PlugIns.PlugIn.Assembly");
    private readonly ImmutableArray<ISymbol> _find = host.Members("M:Rhino.PlugIns.PlugIn.Find(System.Guid)");
    private readonly INamedTypeSymbol? _guid = host.Type(typeof(Guid));

    internal override ImmutableArray<OperationKind> Kinds => [OperationKind.Invocation, OperationKind.PropertyReference];

    protected override IEnumerable<IdentityUse> Facts(IOperation operation, OperationAnalysisContext analysis) {
        if (analysis.ContainingSymbol is not IMethodSymbol method || CallGraph.EnclosingFunction(operation) is not null || IsInside<INameOfOperation>(operation)) return [];

        ISymbol? Origin(IOperation? value)
            => value is null || !InheritsFrom(value.Type, plugIn) ? null : host.Flow(analysis).ReachingDefinitions(value) switch {
                [IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }] => method.OriginalDefinition,
                [IParameterReferenceOperation { Parameter: var input }] => input.OriginalDefinition,
                _ => null,
            };

        return operation switch {
            IInvocationOperation { TargetMethod: var target, Instance: var instance } call
                when IsInSource(target) && !target.IsAsync && !target.IsIterator && (!call.IsVirtual || IsNonVirtual(target))
                => [
                    .. Origin(instance) is { } receiver ? new[] { new IdentityUse(receiver, target.OriginalDefinition) } : [],
                    .. from argument in call.Arguments
                       where argument.Parameter is { RefKind: RefKind.None }
                       let origin = Origin(argument.Value)
                       where origin is not null
                       select new IdentityUse(origin, argument.Parameter!.OriginalDefinition),
                ],
            IPropertyReferenceOperation { Property: var property, Instance: { } owner } read
                when IsOneOf(property, _identity) && Origin(owner) is { } source && host.Flow(analysis) is var flow
                    && flow.Copies(read).Any(use => flow.ReachingDefinitions(use) is [var value] && value.Syntax == read.Syntax
                        && Consumed(use, method, flow))
                => [new(source, Passed: null, read)],
            _ => [],
        };
    }

    private bool Consumed(IOperation use, IMethodSymbol method, DataFlow flow)
        => ExplicitParent(use) switch {
            _ when Variable(use) is { } variable && flow.Guarded(use, (condition, outcome) => condition switch {
                IBinaryOperation binary when binary.OperatorKind is BinaryOperatorKind.NotEquals or BinaryOperatorKind.Equals
                    && (binary.OperatorKind is BinaryOperatorKind.NotEquals) == outcome
                    => IsSame(Variable(SkipConversions(IsNullConstant(binary.LeftOperand) ? binary.RightOperand : binary.LeftOperand)), variable)
                        && (IsNullConstant(binary.LeftOperand) || IsNullConstant(binary.RightOperand)),
                IIsPatternOperation { Value: var tested, Pattern: var pattern } when IsSame(Variable(SkipConversions(tested)), variable)
                    => outcome ? pattern is INegatedPatternOperation { Pattern: IConstantPatternOperation { Value: var inverse } } && IsNullConstant(inverse)
                        : pattern is IConstantPatternOperation { Value: var expected } && IsNullConstant(expected),
                _ => false,
            }) => false,
            IMemberReferenceOperation { Instance: var receiver } when use.Type?.IsReferenceType is true => receiver == use,
            IInvocationOperation { Instance: var receiver } when use.Type?.IsReferenceType is true => receiver == use,
            IArgumentOperation { Parent: IInvocationOperation call } => IsOneOf(call.TargetMethod, _find) && ExplicitParent(call) is IReturnOperation or IMemberReferenceOperation,
            ISimpleAssignmentOperation { Target: IFieldReferenceOperation { Field: { IsReadOnly: true } field } } assignment
                when IsSame(use.Type, _guid) && method.MethodKind is MethodKind.Constructor
                => (method.DeclaredAccessibility is not Accessibility.Private || method.ContainingType.InstanceConstructors.Length is 1)
                    && flow.ExitsNormally(assignment, step => step is IFieldReferenceOperation write && IsSame(write.Field, field) && IsWrite(write)),
            _ => false,
        };

    protected override IEnumerable<Diagnostic> Find(ImmutableArray<IdentityUse> facts, CompilationAnalysisContext end) {
        ILookup<ISymbol, IdentityUse> uses = facts.ToLookup(static fact => fact.Source, SymbolEqualityComparer.Default);
        IEnumerable<ISymbol> roots = uses.Select(static group => group.Key).OfType<IMethodSymbol>().Where(static method => method.MethodKind is MethodKind.Constructor);
        return [
            .. from source in TraverseBreadthFirst(roots, current => uses[current].Select(static edge => edge.Passed).OfType<ISymbol>(), SymbolEqualityComparer.Default)
               from read in uses[source].Select(static use => use.Read).OfType<IPropertyReferenceOperation>()
               select Diagnostic.Create(Descriptors.EarlyPlugInIdentity, read.Syntax.GetLocation(), read.Property.Name),
            .. host.PlugInRole is RhinoPlugInRole.Entry ? Entry(end.Compilation.Assembly) : [],
        ];
    }

    private IEnumerable<Diagnostic> Entry(IAssemblySymbol assembly) {
        ImmutableArray<INamedTypeSymbol> exports = [.. CallGraph.Types(assembly.GlobalNamespace)
            .Where(type => !type.IsAbstract && RhinoCommonSymbols.IsPublic(type) && InheritsFrom(type, plugIn))];
        Location site = exports.FirstOrDefault()?.Locations.FirstOrDefault() ?? Location.None;
        return exports switch {
            [] => [Diagnostic.Create(Descriptors.PlugInEntry, site, "it exports no concrete plug-in")],
            [_, _, ..] => [Diagnostic.Create(Descriptors.PlugInEntry, site, "it exports multiple concrete plug-ins")],
            [var type] when !RhinoCommonSymbols.IsDiscovered(type)
                => [Diagnostic.Create(Descriptors.PlugInEntry, site, "its plug-in is open generic or lacks a public parameterless constructor")],
            _ when sdk.AssemblyId is not { } id || (host.PlugInId is { } expected && expected != id)
                => [Diagnostic.Create(Descriptors.PlugInEntry, site, "its assembly GUID is missing, empty or differs from the declared plug-in ID")],
            _ => [],
        };
    }
}
