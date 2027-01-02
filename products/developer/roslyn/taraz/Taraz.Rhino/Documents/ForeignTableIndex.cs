using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Documents;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ForeignTableIndexRule() : CompilationStartAnalyzer(Descriptors.ForeignTableIndex) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        if (sdk.Document is null) return [];

        ImmutableArray<ISymbol> archiveTables = host.Members("P:Rhino.FileIO.File3dm.Objects", "P:Rhino.FileIO.File3dm.InstanceDefinitions",
            "P:Rhino.FileIO.File3dm.AllInstanceDefinitions", "P:Rhino.FileIO.File3dm.AllMaterials", "P:Rhino.FileIO.File3dm.AllLayers");
        ImmutableArray<ISymbol> fileIndexes = host.Members("O:Rhino.FileIO.File3dmMaterialTable.AddMaterial", "O:Rhino.FileIO.File3dmLayerTable.AddLayer",
            "O:Rhino.FileIO.File3dmLayerTable.AddDefaultLayer");
        ImmutableArray<ISymbol> filePositions = host.Members("O:Rhino.FileIO.File3dmInstanceDefinitionTable.FindIndex", "O:Rhino.FileIO.File3dmObjectTable.AddInstanceObject",
            "M:Rhino.FileIO.File3dmMaterialTable.FindIndex(System.Int32)", "M:Rhino.FileIO.File3dmLayerTable.FindIndex(System.Int32)");
        INamedTypeSymbol? guid = host.Type(typeof(Guid));
        ImmutableArray<ISymbol> fileLookups = [
            .. filePositions,
            .. host.Members("M:Rhino.FileIO.File3dmLayerTable.FindName(System.String,System.Guid)",
                "M:Rhino.FileIO.File3dmLayerTable.FindNameHash(Rhino.FileIO.NameHash)"),
            .. archiveTables.OfType<IPropertySymbol>().SelectMany(static property => BaseTypesAndSelf(property.Type))
                .SelectMany(static type => type.GetMembers("FindId")).OfType<IMethodSymbol>()
                .Where(method => method.Parameters is [var id] && IsSame(id.Type, guid)),
        ];
        INamedTypeSymbol? archiveDefinitions = host.Type("T:Rhino.FileIO.File3dmInstanceDefinitionTable");
        INamedTypeSymbol? archivedDefinition = host.Type("T:Rhino.DocObjects.InstanceDefinitionGeometry");
        ImmutableArray<IMethodSymbol> archiveAdditions = GetMethods(archiveDefinitions, "Add", "AddLinked")
            .RemoveAll(static method => method.ReturnType.SpecialType is not SpecialType.System_Int32);
        ImmutableArray<ISymbol> members = [
            .. sdk.TableTypes.SelectMany(static table => table.GetMembers()),
            .. host.Members("T:Rhino.DocObjects.ObjectAttributes", "T:Rhino.DocObjects.Layer", "T:Rhino.DocObjects.SectionStyle",
                "T:Rhino.DocObjects.InstanceDefinition", "T:Rhino.DocObjects.ModelComponent").OfType<INamedTypeSymbol>().SelectMany(static type => type.GetMembers()),
        ];
        ImmutableHashSet<ISymbol> indexes = [
            with(DeclarationComparer.s_shared),
            .. archiveAdditions,
            .. fileIndexes.OfType<IMethodSymbol>().Where(static method => method.ReturnType.SpecialType is SpecialType.System_Int32),
            .. members.Where(static member => MemberType(member)?.SpecialType is SpecialType.System_Int32
                && (IsIndexName(member.Name) || (member is IMethodSymbol && (member.Name is "Duplicate" or "LinetypeIndexForObject"
                    || member.Name.StartsWith("Find", StringComparison.Ordinal) || member.Name.StartsWith("Add", StringComparison.Ordinal)
                    || member.Name.StartsWith("Create", StringComparison.Ordinal))))),
        ];
        ILookup<ISymbol, int> positions = (
            from method in members.Concat(filePositions).OfType<IMethodSymbol>()
            where method is { IsStatic: false, MethodKind: MethodKind.Ordinary }
            from parameter in method.Parameters
            where IsPosition(parameter)
            select (Method: method, parameter.Ordinal)).ToLookup(static ISymbol (row) => row.Method, static row => row.Ordinal, DeclarationComparer.s_shared);
        ImmutableArray<ISymbol> consumers = [
            .. positions.Select(static group => group.Key),
            .. members.OfType<IPropertySymbol>().Where(static property => !property.IsStatic
                && (property is { IsIndexer: true, Parameters: [{ Type.SpecialType: SpecialType.System_Int32 }] }
                    || (property is { SetMethod: not null, Type.SpecialType: SpecialType.System_Int32 } && IsIndexName(property.Name)))),
        ];

        bool IsIndex(ISymbol member) => OverriddenMembersAndSelf(member).Any(indexes.Contains);
        bool IsTable(ISymbol member) => sdk.Tables.Contains(member) || IsOneOf(member, archiveTables);

        IOperation? TableOwner(IOperation value)
            => value switch {
                _ when TargetSymbol(value) is { } member && !IsTable(member)
                    && (IsIndex(member) || IsOneOf(member, fileLookups) || IsOneOf(member, sdk.ObjectStates) || sdk.IsTableMember(member)) => CallGraph.Instance(value),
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
                IInvocationOperation call when OverriddenMembersAndSelf(call.TargetMethod).FirstOrDefault(positions.Contains) is { } contract
                    => call.Arguments.Where(argument => !argument.IsImplicit && argument.Parameter is { } parameter && positions[contract].Contains(parameter.Ordinal))
                        .Select(static argument => argument.Value),
                IPropertyReferenceOperation { Property.IsIndexer: true, Arguments: [{ Value: var index }] } => [index],
                IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation assignment } when assignment.Target == operation => [assignment.Value],
                _ => [],
            };

        static ImmutableArray<IOperation> Positions(IOperation value, DataFlow flow)
            => value.Type?.SpecialType is SpecialType.System_Int32 ? [value]
                : flow.ReachingDefinitions(value) is [var source] ? InitializedElements(source) : [];

        return [
            new AnalyzerAction.MemberReference(consumers, (operation, analysis)
                => TargetSymbol(operation) is { } member && CallGraph.Instance(operation) is { } table
                    && host.Flow(analysis) is var flow && TableDocument(table, flow) is { IsEmpty: false } target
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
