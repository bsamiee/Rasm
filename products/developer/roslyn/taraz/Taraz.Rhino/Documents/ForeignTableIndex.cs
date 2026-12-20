using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Documents;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ForeignTableIndexRule() : CompilationStartAnalyzer(Descriptors.ForeignTableIndex) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        if (sdk.Document is null) return [];

        ImmutableArray<ISymbol> archiveTables = host.Members("P:Rhino.FileIO.File3dm.Objects", "P:Rhino.FileIO.File3dm.InstanceDefinitions");
        INamedTypeSymbol? archiveDefinitions = host.Type("T:Rhino.FileIO.File3dmInstanceDefinitionTable");
        INamedTypeSymbol? archivedDefinition = host.Type("T:Rhino.DocObjects.InstanceDefinitionGeometry");
        ImmutableArray<IMethodSymbol> archiveAdditions = GetMethods(archiveDefinitions, "Add", "AddLinked")
            .RemoveAll(static method => method.ReturnType.SpecialType is not SpecialType.System_Int32);
        ImmutableArray<ISymbol> instanceIndexes = host.Members(
            "M:Rhino.FileIO.File3dmInstanceDefinitionTable.FindIndex(System.Int32)",
            "M:Rhino.FileIO.File3dmObjectTable.AddInstanceObject(System.Int32,Rhino.Geometry.Transform)",
            "M:Rhino.FileIO.File3dmObjectTable.AddInstanceObject(System.Int32,Rhino.Geometry.Transform,Rhino.DocObjects.ObjectAttributes)",
            "M:Rhino.DocObjects.Tables.ObjectTable.AddInstanceObject(System.Int32,Rhino.Geometry.Transform)",
            "M:Rhino.DocObjects.Tables.ObjectTable.AddInstanceObject(System.Int32,Rhino.Geometry.Transform,Rhino.DocObjects.ObjectAttributes)",
            "M:Rhino.DocObjects.Tables.ObjectTable.AddInstanceObject(System.Int32,Rhino.Geometry.Transform,Rhino.DocObjects.ObjectAttributes,Rhino.DocObjects.HistoryRecord,System.Boolean)");
        ImmutableArray<ISymbol> members = [
            .. sdk.TableTypes.SelectMany(static table => table.GetMembers()),
            .. host.Members("T:Rhino.DocObjects.ObjectAttributes", "T:Rhino.DocObjects.Layer", "T:Rhino.DocObjects.SectionStyle",
                "T:Rhino.DocObjects.InstanceDefinition", "T:Rhino.DocObjects.ModelComponent").OfType<INamedTypeSymbol>().SelectMany(static type => type.GetMembers()),
        ];
        ImmutableHashSet<ISymbol> indexes = [
            with(DeclarationComparer.s_shared),
            .. archiveAdditions,
            .. members.Where(static member => MemberType(member)?.SpecialType is SpecialType.System_Int32
                && (IsIndexName(member.Name) || (member is IMethodSymbol && (member.Name is "Duplicate" or "LinetypeIndexForObject"
                    || member.Name.StartsWith("Find", StringComparison.Ordinal) || member.Name.StartsWith("Add", StringComparison.Ordinal)
                    || member.Name.StartsWith("Create", StringComparison.Ordinal))))),
        ];
        ImmutableArray<ISymbol> consumers = [.. instanceIndexes, .. members.Where(static member => !member.IsStatic && member switch {
            IMethodSymbol { MethodKind: MethodKind.Ordinary } method => method.Parameters.Any(IsPosition),
            IPropertySymbol { IsIndexer: true, Parameters: [{ Type.SpecialType: SpecialType.System_Int32 }] } => true,
            IPropertySymbol { SetMethod: not null, Type.SpecialType: SpecialType.System_Int32 } => IsIndexName(member.Name),
            _ => false,
        }).Where(member => !IsOneOf(member, instanceIndexes))];

        bool IsIndex(ISymbol member) => OverriddenMembersAndSelf(member).Any(indexes.Contains);
        bool IsTable(ISymbol member) => sdk.Tables.Contains(member) || IsOneOf(member, archiveTables);

        IOperation? TableOwner(IOperation value)
            => value switch {
                _ when TargetSymbol(value) is { } member && !IsTable(member)
                    && (IsIndex(member) || IsOneOf(member, sdk.ObjectStates) || sdk.IsTableMember(member)) => CallGraph.Instance(value),
                _ when IsSame(value.Type, archivedDefinition) && CallGraph.Instance(value) is { } owner && IsSame(owner.Type, archiveDefinitions) => owner,
                _ => RhinoCommonSymbols.SourceCollection(value),
            };

        ImmutableArray<object> TableDocument(IOperation value, DataFlow flow)
            => flow.ReachingDefinitions(value, TableOwner) is [IPropertyReferenceOperation { Property: var table, Instance: { } document }] && IsTable(table)
                ? flow.Identity(document) : [];

        ImmutableArray<object> ComparedDocument(IOperation operand, DataFlow flow)
            => flow.Identity(operand) switch {
                [.. var owner, IPropertySymbol serial] when IsOneOf(serial, sdk.Serials) => owner,
                var identity => identity,
            };

        bool ProvesSameDocument(IOperation condition, bool outcome, ImmutableArray<object> source, ImmutableArray<object> target, DataFlow flow)
            => DataFlow.Compared(condition, sdk.Equalities) is (var left, var right, var equal) && equal == outcome
            && (ComparedDocument(left, flow), ComparedDocument(right, flow)) is var (first, second)
            && ((DataFlow.SameIdentity(first, source) && DataFlow.SameIdentity(second, target))
                || (DataFlow.SameIdentity(second, source) && DataFlow.SameIdentity(first, target)));

        IEnumerable<IOperation> UsedIndexes(IOperation operation)
            => operation switch {
                IInvocationOperation call when IsOneOf(call.TargetMethod, instanceIndexes) && Argument(call, 0) is { } index => [index],
                IInvocationOperation call => call.Arguments.Where(static argument => !argument.IsImplicit && argument.Parameter is { } parameter && IsPosition(parameter))
                    .Select(static argument => argument.Value),
                IPropertyReferenceOperation { Property.IsIndexer: true, Arguments: [{ Value: var index }] } => [index],
                IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation assignment } when assignment.Target == operation => [assignment.Value],
                _ => [],
            };

        static ImmutableArray<IOperation> Positions(IOperation value, DataFlow flow)
            => value.Type?.SpecialType is SpecialType.System_Int32 ? [value]
                : flow.ReachingDefinitions(value) is [var source] ? RhinoCommonSymbols.InitializedElements(source) : [];

        return [
            new AnalyzerAction.MemberReference(consumers, (operation, analysis)
                => TargetSymbol(operation) is { } member && CallGraph.Instance(operation) is { } table
                    && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && TableDocument(table, flow) is { IsEmpty: false } target
                    ? UsedIndexes(operation).SelectMany(value => Positions(value, flow)).Select(item => flow.ReachingDefinitions(item) is [var origin] && TargetSymbol(origin) is { } source && IsIndex(source)
                        && TableDocument(origin, flow) is { IsEmpty: false } document && !DataFlow.SameIdentity(document, target)
                        && !flow.Guarded(operation, (condition, outcome) => ProvesSameDocument(condition, outcome, document, target, flow))
                        ? Diagnostic.Create(Descriptors.ForeignTableIndex, operation.Syntax.GetLocation(), DisplayName(member), DisplayName(source))
                        : null).OfType<Diagnostic>().Take(1)
                    : []),
        ];
    }

    private static bool IsPosition(IParameterSymbol parameter)
        => parameter is {
            RefKind: RefKind.None,
            Type: { SpecialType: SpecialType.System_Int32 } or IArrayTypeSymbol { ElementType.SpecialType: SpecialType.System_Int32 }
                or INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Collections_Generic_IEnumerable_T, TypeArguments: [{ SpecialType: SpecialType.System_Int32 }] },
        } && IsIndexName(parameter.Name);

    private static bool IsIndexName(string name)
        => name.EndsWith("Index", StringComparison.OrdinalIgnoreCase) || name.EndsWith("Indices", StringComparison.OrdinalIgnoreCase);
}
