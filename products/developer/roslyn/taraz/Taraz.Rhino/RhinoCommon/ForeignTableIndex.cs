using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ForeignTableIndexRule() : CompilationStartAnalyzer(Descriptors.ForeignTableIndex) {
    private static readonly ImmutableArray<(string Owner, ImmutableArray<string> Consumers, ImmutableArray<string> Sources)> s_members = [
        ("Tables.LayerTable",
            ["SetCurrentLayerIndex", "FindNext", "FindIndex", "Modify", "ForceLayerVisible", "UndoModify", "Delete", "Purge", "Undelete", "Duplicate"],
            ["CurrentLayerIndex", "Find", "FindNext", "FindByFullPath", "Add", "AddPath", "CreateLayer", "AddReferenceLayer"]),
        ("Tables.MaterialTable", ["CurrentMaterialIndex", "FindIndex", "Modify", "ResetMaterial", "DeleteAt"], ["CurrentMaterialIndex", "Find", "Add"]),
        ("Tables.LinetypeTable",
            ["SetCurrentLinetypeIndex", "FindIndex", "Modify", "UndoModify", "Delete", "Undelete"],
            ["CurrentLinetypeIndex", "Find", "Add", "AddReferenceLinetype", "LinetypeIndexForObject"]),
        ("Tables.DimStyleTable", ["SetCurrent", "SetCurrentDimensionStyleIndex", "FindIndex", "Modify", "Delete"], ["CurrentIndex", "Add"]),
        ("Tables.InstanceDefinitionTable",
            ["Modify", "UndoModify", "ModifyGeometry", "ModifyInsertionPoint", "ModifyInsertionPlane", "ModifySourceArchive", "Delete", "Purge", "Undelete",
                "UpdateLinkedInstanceDefinition", "Export"],
            ["InstanceDefinitionIndex", "Add", "CreateFromFile"]),
        ("Tables.GroupTable",
            ["FindIndex", "AddToGroup", "Delete", "Undelete", "IsDeleted", "GroupName", "ChangeGroupName", "Hide", "Show", "Lock", "Unlock", "GroupObjectCount", "GroupMembers"],
            ["Find", "Add"]),
        ("Tables.HatchPatternTable", ["CurrentHatchPatternIndex", "FindIndex", "Modify", "Delete", "Rename"], ["CurrentHatchPatternIndex", "Find", "Add"]),
        ("Tables.SectionStyleTable", ["FindIndex", "Modify", "Delete", "InUse"], ["Find", "Add", "AddReferenceSectionStyle"]),
        ("Tables.LightTable", ["FindIndex", "Modify", "Delete", "Undelete"], ["Find", "Add"]),
        ("Tables.NamedViewTable",
            ["Delete", "Rename", "Restore", "RestoreWithAspectRatio", "RestoreAnimated", "RestoreAnimatedConstantSpeed", "RestoreAnimatedConstantTime"],
            ["FindByName", "Add"]),
        ("Tables.NamedConstructionPlaneTable", ["Delete"], ["Find", "Add"]),
        ("Tables.BitmapTable", ["FindIndex", "ExportToFile"], ["AddBitmap"]),
        ("Tables.MarkupTable", ["FindIndex", "Modify", "Duplicate", "Delete", "GetObjectIds", "View", "Edit"], ["Find", "Add", "AddReferenceMarkup", "Create", "Duplicate"]),
        ("Tables.PageViewGroupTable", ["FindIndex", "Modify", "UndoModify", "Delete", "Undelete"], ["Add"]),
        ("Tables.ObjectTable", ["FindByGroup", "AddInstanceObject", "ReplaceInstanceObject"], []),
        ("ObjectAttributes",
            ["LayerIndex", "LinetypeIndex", "MaterialIndex", "SectionStyleIndex", "IsInGroup", "AddToGroup", "RemoveFromGroup"],
            ["LayerIndex", "LinetypeIndex", "MaterialIndex", "SectionStyleIndex"]),
        ("Layer", ["LinetypeIndex", "RenderMaterialIndex", "SectionStyleIndex", "IsChildOf", "IsParentOf"], ["LayerIndex", "LinetypeIndex", "RenderMaterialIndex", "SectionStyleIndex"]),
        ("SectionStyle", ["HatchIndex", "BoundaryLinetypeIndex"], ["HatchIndex", "BoundaryLinetypeIndex"]),
        ("InstanceDefinition", ["UsesLayer", "UsesLinetype"], []),
        ("ModelComponent", [], ["Index"]),
    ];

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        if (sdk.Document is null) return [];

        ImmutableArray<(INamedTypeSymbol Type, ImmutableArray<string> Consumers, ImmutableArray<string> Sources)> owners = [
            .. from row in s_members
               from type in host.Members($"T:Rhino.DocObjects.{row.Owner}").OfType<INamedTypeSymbol>()
               select (type, row.Consumers, row.Sources),
        ];
        INamespaceSymbol? tableNamespace = sdk.Objects.OfType<IPropertySymbol>().FirstOrDefault()?.Type.ContainingNamespace;
        ImmutableHashSet<ITypeSymbol> tableTypes = [
            with(DeclarationComparer.s_shared),
            .. owners.Where(row => IsSame(row.Type.ContainingNamespace, tableNamespace)).SelectMany(static row => BaseTypesAndSelf(row.Type))
                .Where(static type => type.SpecialType is not SpecialType.System_Object),
        ];
        ImmutableHashSet<ISymbol> tables = [
            with(DeclarationComparer.s_shared), .. sdk.Document.GetMembers().OfType<IPropertySymbol>().Where(property => !property.IsStatic && tableTypes.Contains(property.Type)),
        ];
        ImmutableArray<ISymbol> consumers = [
            .. tableTypes.SelectMany(static type => type.GetMembers()).OfType<IPropertySymbol>()
                .Where(static property => property is { IsIndexer: true, Parameters: [{ Type.SpecialType: SpecialType.System_Int32 }] }),
            .. from row in owners from name in row.Consumers from member in row.Type.GetMembers(name) select member,
        ];
        ImmutableHashSet<ISymbol> indexes = [
            with(DeclarationComparer.s_shared),
            .. from row in owners
               from name in row.Sources
               from member in row.Type.GetMembers(name)
               where MemberType(member)?.SpecialType is SpecialType.System_Int32
               select member,
        ];
        ImmutableHashSet<ISymbol> positions = [
            with(DeclarationComparer.s_shared),
            .. consumers.OfType<IMethodSymbol>().Select(static method => method.Parameters.FirstOrDefault(static parameter => parameter.RefKind is RefKind.None
                && parameter.Type is { SpecialType: SpecialType.System_Int32 }
                    or INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Collections_Generic_IEnumerable_T, TypeArguments: [{ SpecialType: SpecialType.System_Int32 }] }))
                .OfType<IParameterSymbol>(),
        ];

        bool IsIndex(ISymbol member) => OverriddenMembersAndSelf(member).Any(indexes.Contains);

        IOperation? TableOwner(IOperation value)
            => value switch {
                _ when TargetSymbol(value) is { } member && !tables.Contains(member)
                    && (IsIndex(member) || IsOneOf(member, sdk.ObjectStates) || (member.ContainingType is { } owner && tableTypes.Contains(owner))) => CallGraph.Instance(value),
                _ => RhinoCommonSymbols.SourceCollection(value),
            };

        ImmutableArray<object> TableDocument(IOperation value, DataFlow flow)
            => flow.ReachingDefinitions(value, TableOwner) is [IPropertyReferenceOperation { Property: var table, Instance: { } document }] && tables.Contains(table)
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

        IOperation? Position(IOperation operation)
            => operation switch {
                IInvocationOperation call => call.Arguments.FirstOrDefault(argument => !argument.IsImplicit && argument.Parameter is { } parameter && positions.Contains(parameter))?.Value,
                IPropertyReferenceOperation { Property.IsIndexer: true, Arguments: [{ Value: var index }] } => index,
                IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation assignment } when assignment.Target == operation => assignment.Value,
                _ => null,
            };

        static ImmutableArray<IOperation> Positions(IOperation value, DataFlow flow)
            => value.Type?.SpecialType is SpecialType.System_Int32 ? [value]
                : flow.ReachingDefinitions(value) is [var source] ? RhinoCommonSymbols.InitializedElements(source) : [];

        return [
            new AnalyzerAction.MemberReference(consumers, (operation, analysis)
                => TargetSymbol(operation) is { } member && CallGraph.Instance(operation) is { } table && Position(operation) is { } value
                    && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && TableDocument(table, flow) is { IsEmpty: false } target
                    ? Positions(value, flow).Select(item => flow.ReachingDefinitions(item) is [var origin] && TargetSymbol(origin) is { } source && IsIndex(source)
                        && TableDocument(origin, flow) is { IsEmpty: false } document && !DataFlow.SameIdentity(document, target)
                        && !flow.Guarded(operation, (condition, outcome) => ProvesSameDocument(condition, outcome, document, target, flow))
                        ? Diagnostic.Create(Descriptors.ForeignTableIndex, operation.Syntax.GetLocation(), DisplayName(member), DisplayName(source))
                        : null).OfType<Diagnostic>().Take(1)
                    : []),
        ];
    }
}
