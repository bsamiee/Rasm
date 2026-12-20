using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Geometry;

namespace Taraz.Rhino.Interop;

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class UnusedGroups(CompilationStart host, INamedTypeSymbol owner, ISymbol removal, ISymbol newId) : ScopeAnalyzer<IFieldReferenceOperation, SymbolAnalysisContext> {
    internal override ImmutableArray<OperationKind> Kinds => [OperationKind.FieldReference];

    protected override IEnumerable<IFieldReferenceOperation> Facts(IOperation operation, OperationAnalysisContext analysis)
        => operation is IFieldReferenceOperation { Field: { DeclaredAccessibility: Accessibility.Private, Type: var type } field } read
            && !IsInside<INameOfOperation>(read) && IsSame(field.ContainingType, owner) && IsSame(newId.ContainingType, type)
            ? [read]
            : [];

    protected override IEnumerable<Diagnostic> Find(ImmutableArray<IFieldReferenceOperation> facts, SymbolAnalysisContext end)
        => from reads in facts.ToLookup(static read => OriginalDeclaration(read.Field), SymbolEqualityComparer.Default)
           where reads.All(read => read.Parent is IArgumentOperation { Parent: IInvocationOperation call } && IsSame(call.TargetMethod, removal))
               && reads.Key.DeclaringSyntaxReferences is [var declaration]
               && declaration.GetSyntax(end.CancellationToken) is VariableDeclaratorSyntax { Initializer.Value: var value }
               && host.Operation(value, end.CancellationToken) is IInvocationOperation creation && IsSame(creation.TargetMethod, newId)
           from read in reads
           select Diagnostic.Create(Descriptors.IgnoredArgument, read.Syntax.GetLocation(), DisplayName(removal), read.Syntax,
               "an item was added with that group, as `Add` without one stores an empty identifier");
}

internal abstract class ArgumentAnalysis(CompilationStart host) {
    protected CompilationStart Host { get; } = host;

    protected AnalyzerAction Check<T>(ImmutableArray<ISymbol> members, Func<T, Func<DataFlow>, IEnumerable<Diagnostic>> find) where T : class, IOperation
        => new AnalyzerAction.MemberReference(members, (operation, analysis) => operation is T match
            ? find(match, () => Host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)) : []);

    protected static Diagnostic Ignored(IOperation operation, object argument, string condition, IOperation? site = null, object? subject = null)
        => Diagnostic.Create(Descriptors.IgnoredArgument, (site ?? operation).Syntax.GetLocation(),
            subject ?? (TargetSymbol(operation) is { } member ? DisplayName(member) : operation.Syntax), argument, condition);

    protected static (ImmutableArray<IOperation> Nearest, bool FromEntry) PropertyWrites(DataFlow flow, IOperation use, IOperation creation, ISymbol property)
        => flow.Before(use, step => step is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation target } write
            && IsSame(target.Property, property) && flow.Sets(write, creation));

    protected static IEnumerable<IOperation> AssignedValues(DataFlow flow, IOperation use, IOperation creation, ISymbol property)
        => PropertyWrites(flow, use, creation, property).Nearest.OfType<ISimpleAssignmentOperation>().SelectMany(write => flow.ReachingDefinitions(write.Value));
}

file sealed class StorageArguments(CompilationStart start, RhinoCommonSymbols sdk) : ArgumentAnalysis(start) {
    internal IEnumerable<AnalyzerAction> Actions() => [.. StoredData(), Blocks()];

    private IEnumerable<AnalyzerAction> StoredData() {
        INamedTypeSymbol? userData = Host.Type("T:Rhino.DocObjects.Custom.UserData");
        INamedTypeSymbol? point = Host.Type("T:Rhino.Geometry.Point");
        ImmutableArray<ISymbol> ids = Host.Members($"P:{typeof(Type).FullName}.{nameof(Type.GUID)}");
        ImmutableArray<ISymbol> data = Host.Members("P:Rhino.Runtime.CommonObject.UserDictionary", "P:Rhino.Runtime.CommonObject.UserData");
        ImmutableArray<ISymbol> changes = Host.Members(
            "O:Rhino.Collections.ArchivableDictionary.Set", "O:Rhino.Collections.ArchivableDictionary.SetEnumValue",
            "O:Rhino.Collections.ArchivableDictionary.AddContentsFrom", "O:Rhino.Collections.ArchivableDictionary.ReplaceContentsWith",
            "M:Rhino.DocObjects.Custom.UserDataList.Add(Rhino.DocObjects.Custom.UserData)", "P:Rhino.Collections.ArchivableDictionary.Item(System.String)");
        ImmutableArray<ISymbol> strings = Host.Members("M:Rhino.Geometry.GeometryBase.SetUserString(System.String,System.String)");
        ImmutableArray<ISymbol> slots = Host.Members("O:Rhino.Render.RenderContent.SetChildSlotParameter");
        ImmutableArray<ISymbol> setters = [.. slots, .. Host.Members("O:Rhino.Render.RenderContent.SetExtraRequirementParameter")];
        IFieldSymbol? optional = Host.Members("F:Grasshopper2.Parameters.Requirement.MayBeMissing").OfType<IFieldSymbol>().FirstOrDefault();
        INamedTypeSymbol? modular = Host.Type("T:Grasshopper2.Components.ModularInputAdder");
        ImmutableArray<ISymbol> inputs = Host.Members("P:Grasshopper2.Components.InputAdder.Item(System.Int32)", "P:Grasshopper2.Components.ModularInputAdder.Item(System.Int32)");
        ImmutableArray<ISymbol> hidden = [
            .. modular?.GetMembers().OfType<IMethodSymbol>().Where(static method => !method.ReturnsVoid && method.Name.StartsWith("AddHidden", StringComparison.Ordinal)) ?? [],
        ];

        bool IsPoint(IOperation value) => IsSame(SkipConversions(value).Type, point);
        bool PointValue(IOperation value, Func<DataFlow> flow)
            => IsPoint(value) || (IsSame(SkipConversions(value).Type, sdk.Geometry) && flow().ReachingDefinitions(value) is { IsEmpty: false } origins && origins.All(IsPoint));

        INamedTypeSymbol? UserType(IOperation id)
            => SkipConversions(id) is IPropertyReferenceOperation { Instance: ITypeOfOperation { TypeOperand: INamedTypeSymbol type }, Property: var property }
                && IsOneOf(property, ids) && InheritsFrom(type, userData) && IsInSource(type) ? type : null;

        bool WritesPointData(DataFlow flow, IOperation step, IOperation geometry)
            => (step is ISimpleAssignmentOperation { Target: var target } ? target : step) is var change && CallGraph.Instance(change) is { } receiver
            && (IsOneOf(TargetSymbol(change), strings) ? flow.SameOrigin(receiver, geometry, static _ => true)
                : (step is IInvocationOperation or ISimpleAssignmentOperation && IsOneOf(TargetSymbol(change), changes)
                    && flow.ReachingDefinitions(receiver) is [IPropertyReferenceOperation { Instance: { } owner, Property: var source }]
                    && IsOneOf(source, data) && flow.SameOrigin(owner, geometry, static _ => true)));

        return [
            Check<IInvocationOperation>(Host.Members("O:Rhino.FileIO.File3dmObject.TryReadUserData"), (call, flow)
                => Argument(call, 0) is { } id && flow().ReachingDefinitions(id).Select(UserType).Distinct(SymbolEqualityComparer.Default).ToImmutableArray() is [{ } type]
                    ? [Ignored(call, type.Name, "the data is opaque. Read registered classes through UserData.Find")] : []),
            Check<IInvocationOperation>(Host.Members("M:Rhino.Geometry.GeometryBase.DataCRC(System.UInt32)"), (call, flow)
                => call.Instance is { } geometry && PointValue(geometry, flow)
                    ? [Ignored(call, geometry.Syntax, "point locations are compared separately because the checksum omits them")] : []),
            Check<IInvocationOperation>(Host.Members("M:Rhino.FileIO.File3dmObjectTable.Add(Rhino.Geometry.GeometryBase,Rhino.DocObjects.ObjectAttributes)"), (call, flow)
                => Argument(call, 0) is { } geometry && PointValue(geometry, flow) && flow() is var state
                    && !state.Before(call, step => WritesPointData(state, step, geometry)).Nearest.IsEmpty
                    ? [Ignored(call, geometry.Syntax, "point user data is attached to the stored geometry because Add copies only the location")] : []),
            Check<IInvocationOperation>(Host.Members(
                "O:Rhino.DocObjects.ObjectAttributes.SetDisplayModeOverride", "M:Rhino.DocObjects.ObjectAttributes.AddHideInDetailOverride(System.Guid)"), static (call, _)
                => !IsResultDiscarded(call) ? [Ignored(call, "the return value as a success condition", "the override is read back because a successful insertion returns false")] : []),
            Check<IInvocationOperation>(setters, (call, flow)
                => call.Instance is { } content && IsOneOf(call.TargetMethod, setters) && !RhinoCommonSymbols.HasOverride(content.Type, slots)
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.SpecialType is SpecialType.System_Object)?.Value is { } value
                    && flow().ReachingDefinitions(value) is { IsEmpty: false } origins && origins.All(origin => IsNullConstant(origin) || sdk.ExcludesVariant(origin.Type))
                    ? [Ignored(call, value.Syntax, "a render parameter reader returned the value, as the base member ignores every other type")] : []),
            Check<IInvocationOperation>(hidden, (call, _)
                => optional is not null && IsResultDiscarded(call) && call.Arguments.FirstOrDefault(argument => IsSame(argument.Parameter?.Type, optional.ContainingType))
                        is { Value.ConstantValue: { HasValue: true, Value: var requirement } }
                    && !Equals(requirement, optional.ConstantValue) && !ContainingBody(call).Descendants().Any(step => IsOneOf(TargetSymbol(step), inputs))
                    ? [Ignored(call, (Argument(call, 0) ?? call).Syntax, "the returned parameter is given a value, as an empty required input stops the component from running")] : []),
        ];
    }

    // --- [BLOCKS]

    private AnalyzerAction Blocks() {
        INamedTypeSymbol? definition = Host.Type("T:Rhino.DocObjects.InstanceDefinition");
        ImmutableArray<ISymbol> indexes = Host.Members("P:Rhino.DocObjects.InstanceDefinition.Index");
        ImmutableArray<ISymbol> removals = Host.Members("O:Rhino.DocObjects.Tables.InstanceDefinitionTable.Delete", "M:Rhino.DocObjects.Tables.InstanceDefinitionTable.Purge(System.Int32)");
        ImmutableArray<IMethodSymbol> tests = GetMethods(definition, "InUse");
        ImmutableArray<IMethodSymbol> reads = GetMethods(definition, "GetReferences", "GetContainers", "UsesDefinition", "UseCount");
        ImmutableArray<ISymbol> filters = Host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Where)}");
        ImmutableArray<ISymbol> copies = Host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToArray)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToList)}");

        bool ChecksNesting(IOperation operation)
            => operation switch {
                IInvocationOperation test when IsOneOf(test.TargetMethod, tests) => Argument(test, 0)?.ConstantValue is not { HasValue: true, Value: 0 },
                IInvocationOperation read => IsOneOf(read.TargetMethod, reads),
                IArgumentOperation { Parent: (IPropertyReferenceOperation or IInvocationOperation { Type.SpecialType: SpecialType.System_Boolean }) and var use, Value: var value }
                    => value.Type?.SpecialType is not SpecialType.System_String && !IsOneOf(TargetSymbol(use), removals)
                        && value.DescendantsAndSelf().Any(part => IsSame(part.Type, definition)),
                _ => false,
            };

        static bool Rejected(IOperation condition, IOperation test)
            => SkipConversions(condition) switch {
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } => SkipConversions(operand) == test,
                IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd, LeftOperand: var left, RightOperand: var right } => Rejected(left, test) || Rejected(right, test),
                _ => false,
            };

        bool Filtered(DataFlow flow, IOperation block, IInvocationOperation test)
            => flow.ReachingDefinitions(block) is [IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var rows } }]
            && TraverseBreadthFirst(flow.ReachingDefinitions(rows), step => step is IInvocationOperation call
                    && (IsOneOf(call.TargetMethod, filters) || IsOneOf(call.TargetMethod, copies)) && Receiver(call) is { } source ? flow.ReachingDefinitions(source) : [])
                .OfType<IInvocationOperation>().Any(filter => IsOneOf(filter.TargetMethod, filters) && Argument(filter, 1) is { } predicate && Lambda(predicate) is { } selector
                    && test.Instance is { } tested && IsSame(Variable(SkipConversions(tested)), selector.Symbol.Parameters[0])
                    && SingleOperation(selector.Body) is { } condition && Rejected(condition, test));

        IOperation? Block(IOperation value, DataFlow flow)
            => IsSame(SkipConversions(value).Type, definition) ? value
                : flow.ReachingDefinitions(value) is [IPropertyReferenceOperation { Instance: { } owner, Property: var property }] && IsOneOf(property, indexes) ? owner : null;

        return Check<IInvocationOperation>(removals, (call, flow)
            => Argument(call, 0) is { } value && ContainingBody(call).Descendants().ToImmutableArray() is var steps && !steps.Any(ChecksNesting)
                && flow() is var state && Block(value, state) is { } block
                && steps.OfType<IInvocationOperation>().FirstOrDefault(test => IsOneOf(test.TargetMethod, tests) && (Filtered(state, block, test)
                    || (state.SameOrigin(test.Instance, block, static _ => true) && state.Guarded(call, (condition, outcome) => !outcome && SkipConversions(condition).Syntax == test.Syntax)))) is { } use
                ? [Ignored(call, use.Syntax, "`InUse(2)` is also false")] : []);
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class IgnoredArgumentRule() : CompilationStartAnalyzer(Descriptors.IgnoredArgument) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        if (sdk.Geometry is null && host.Type("T:Grasshopper2.Components.ModularInputAdder") is null) return [];

        ImmutableArray<ISymbol> removals = host.Members("M:Rhino.DocObjects.Tables.ViewUserInterfaceTable.RemoveByGroupId(System.Guid)");
        ImmutableArray<ISymbol> factories = host.Members($"M:{typeof(Guid).FullName}.{nameof(Guid.NewGuid)}");
        return [
            .. new StorageArguments(host, sdk).Actions(),
            .. new MeshReports(host, sdk).Actions(),
            .. new GeometryArguments(host, sdk).Actions(),
            .. removals is [var removal] && factories is [var factory] ? [
                new AnalyzerAction.NamedType(type => type.GetMembers().OfType<IFieldSymbol>().Any(field
                    => field.DeclaredAccessibility is Accessibility.Private && IsSame(field.Type, factory.ContainingType)) ? new UnusedGroups(host, type, removal, factory) : null),
            ] : Array.Empty<AnalyzerAction>(),
        ];
    }
}
