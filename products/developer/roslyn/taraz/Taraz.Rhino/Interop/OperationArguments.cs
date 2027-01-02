using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Documents.Lifetimes;

namespace Taraz.Rhino.Interop;

// --- [TYPES] ---------------------------------------------------------------------------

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

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class IgnoredArgumentRule() : CompilationStartAnalyzer(Descriptors.IgnoredArgument) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        if (sdk.Geometry is null && host.Type("T:Grasshopper2.Components.ModularInputAdder") is null) return [];

        ImmutableArray<ISymbol> removals = host.Members("M:Rhino.DocObjects.Tables.ViewUserInterfaceTable.RemoveByGroupId(System.Guid)");
        ImmutableArray<ISymbol> factories = host.Members($"M:{typeof(Guid).FullName}.{nameof(Guid.NewGuid)}");
        return [
            .. Storage(host, sdk),
            .. Rendering(host, sdk),
            .. MeshReports(host, sdk),
            .. Shapes(host, sdk),
            .. Transforms(host),
            .. removals is [var removal] && factories is [var factory] ? [
                new AnalyzerAction.NamedType(type => type.GetMembers().OfType<IFieldSymbol>().Any(field
                    => field.DeclaredAccessibility is Accessibility.Private && IsSame(field.Type, factory.ContainingType)) ? new UnusedGroups(host, type, removal, factory) : null),
            ] : Array.Empty<AnalyzerAction>(),
        ];
    }

    private static AnalyzerAction.MemberReference Check<T>(ImmutableArray<ISymbol> members, Func<T, OperationAnalysisContext, IEnumerable<Diagnostic>> find) where T : class, IOperation
        => new(members, (operation, analysis) => operation is T match ? find(match, analysis) : []);

    private static Diagnostic Ignored(IOperation operation, string condition, object? argument = null, IOperation? site = null)
        => Diagnostic.Create(Descriptors.IgnoredArgument, (site ?? operation).Syntax.GetLocation(),
            TargetSymbol(operation) is { } member ? DisplayName(member) : operation.Syntax, argument ?? (site ?? operation).Syntax, condition);

    private static IEnumerable<IOperation> AssignedValues(DataFlow flow, IOperation use, IOperation creation, ISymbol property)
        => flow.MemberWrites(use, creation, property).Nearest.OfType<ISimpleAssignmentOperation>().SelectMany(write => flow.ReachingDefinitions(write.Value));

    private static IEnumerable<AnalyzerAction> Storage(CompilationStart host, RhinoCommonSymbols sdk) {
        INamedTypeSymbol? userData = host.Type("T:Rhino.DocObjects.Custom.UserData");
        INamedTypeSymbol? point = host.Type("T:Rhino.Geometry.Point");
        ImmutableArray<ISymbol> ids = host.Members($"P:{typeof(Type).FullName}.{nameof(Type.GUID)}");
        ImmutableArray<ISymbol> data = host.Members("P:Rhino.Runtime.CommonObject.UserDictionary", "P:Rhino.Runtime.CommonObject.UserData");
        ImmutableArray<ISymbol> changes = host.Members(
            "O:Rhino.Collections.ArchivableDictionary.Set", "O:Rhino.Collections.ArchivableDictionary.SetEnumValue",
            "O:Rhino.Collections.ArchivableDictionary.AddContentsFrom", "O:Rhino.Collections.ArchivableDictionary.ReplaceContentsWith",
            "M:Rhino.DocObjects.Custom.UserDataList.Add(Rhino.DocObjects.Custom.UserData)", "P:Rhino.Collections.ArchivableDictionary.Item(System.String)");
        ImmutableArray<ISymbol> strings = host.Members("M:Rhino.Geometry.GeometryBase.SetUserString(System.String,System.String)");
        ImmutableArray<ISymbol> slots = host.Members("O:Rhino.Render.RenderContent.SetChildSlotParameter");
        ImmutableArray<ISymbol> setters = [.. slots, .. host.Members("O:Rhino.Render.RenderContent.SetExtraRequirementParameter")];
        IFieldSymbol? optional = host.Member("F:Grasshopper2.Parameters.Requirement.MayBeMissing") as IFieldSymbol;
        INamedTypeSymbol? modular = host.Type("T:Grasshopper2.Components.ModularInputAdder");
        ImmutableArray<ISymbol> inputs = host.Members("P:Grasshopper2.Components.InputAdder.Item(System.Int32)", "P:Grasshopper2.Components.ModularInputAdder.Item(System.Int32)");
        ImmutableArray<ISymbol> hidden = [
            .. modular?.GetMembers().OfType<IMethodSymbol>().Where(static method => !method.ReturnsVoid && method.Name.StartsWith("AddHidden", StringComparison.Ordinal)) ?? [],
        ];

        bool IsPoint(IOperation value) => IsSame(SkipConversions(value).Type, point);

        bool PointValue(IOperation value, OperationAnalysisContext analysis)
            => IsPoint(value) || (IsSame(SkipConversions(value).Type, sdk.Geometry) && host.Flow(analysis).ReachingDefinitions(value) is { IsEmpty: false } origins && origins.All(IsPoint));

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
            Check<IInvocationOperation>(host.Members("O:Rhino.FileIO.File3dmObject.TryReadUserData"), (call, analysis)
                => Argument(call, 0) is { } id && host.Flow(analysis).ReachingDefinitions(id).Select(UserType).Distinct(SymbolEqualityComparer.Default).ToImmutableArray() is [{ } type]
                    ? [Ignored(call, "the data is opaque. Read registered classes through UserData.Find", type.Name, site: id)] : []),
            Check<IInvocationOperation>(host.Members("M:Rhino.Geometry.GeometryBase.DataCRC(System.UInt32)"), (call, analysis)
                => call.Instance is { } geometry && PointValue(geometry, analysis)
                    ? [Ignored(call, "point locations are compared separately because the checksum omits them", geometry.Syntax)] : []),
            Check<IInvocationOperation>(host.Members("M:Rhino.FileIO.File3dmObjectTable.Add(Rhino.Geometry.GeometryBase,Rhino.DocObjects.ObjectAttributes)"), (call, analysis)
                => Argument(call, 0) is { } geometry && PointValue(geometry, analysis) && host.Flow(analysis) is var state
                    && !state.Before(call, step => WritesPointData(state, step, geometry)).Nearest.IsEmpty
                    ? [Ignored(call, "point user data is attached to the stored geometry because Add copies only the location", site: geometry)] : []),
            Check<IInvocationOperation>(host.Members(
                "O:Rhino.DocObjects.ObjectAttributes.SetDisplayModeOverride", "M:Rhino.DocObjects.ObjectAttributes.AddHideInDetailOverride(System.Guid)"), static (call, _)
                => !IsResultDiscarded(call) ? [Ignored(call, "the override is read back because a successful insertion returns false", "the return value as a success condition")] : []),
            Check<IInvocationOperation>(setters, (call, analysis)
                => IsOneOf(call.TargetMethod, setters) && slots is [IMethodSymbol slot] && MemberDispatch.UsesImplementation(call, host.Flow(analysis), slot)
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.SpecialType is SpecialType.System_Object)?.Value is { } value
                    && host.Flow(analysis).ReachingDefinitions(value) is { IsEmpty: false } origins && origins.All(origin => IsNullConstant(origin) || sdk.ExcludesVariant(origin.Type))
                    ? [Ignored(call, "a render parameter reader returned the value, as the base member ignores every other type", site: value)] : []),
            Check<IInvocationOperation>(hidden, (call, _)
                => optional is not null && IsResultDiscarded(call) && call.Arguments.FirstOrDefault(argument => IsSame(argument.Parameter?.Type, optional.ContainingType))
                        is { Value: { ConstantValue: { HasValue: true, Value: var requirement } } input }
                    && !Equals(requirement, optional.ConstantValue) && !ContainingBody(call).Descendants().Any(step => IsOneOf(TargetSymbol(step), inputs))
                    ? [Ignored(call, "the returned parameter is given a value, as an empty required input stops the component from running", Argument(call, 0)?.Syntax, input)] : []),
            Blocks(host),
        ];
    }

    private static IEnumerable<AnalyzerAction> Rendering(CompilationStart host, RhinoCommonSymbols sdk) {
        ImmutableArray<ISymbol> reads = host.Members("O:Rhino.Render.PostEffects.PostEffectPipeline.GetChannelForRead");
        ImmutableArray<ISymbol> cpu = host.Members("O:Rhino.Render.PostEffects.PostEffectChannel.CPU");
        ImmutableArray<ISymbol> gpu = host.Members("O:Rhino.Render.PostEffects.PostEffectChannel.GPU");
        ImmutableArray<ISymbol> wraps = host.Members("O:ObjCRuntime.Runtime.GetINativeObject",
            "M:ObjCRuntime.Runtime.GetNSObject``1(System.IntPtr,System.Boolean)", "M:ObjCRuntime.Runtime.GetNSObject(ObjCRuntime.NativeHandle,System.Boolean)");
        ImmutableArray<ISymbol> handles = host.Members("O:ObjCRuntime.NativeHandle.op_Implicit");
        ImmutableArray<IParameterSymbol> ownership = [.. wraps.OfType<IMethodSymbol>().SelectMany(static method => method.Parameters)
            .Where(static parameter => parameter.Name is "owns" && parameter.Type.SpecialType is SpecialType.System_Boolean)];
        ImmutableArray<ISymbol> encoder = host.Members("M:Rhino.Display.DisplayPipeline.GetMetalRenderCommandEncoder");
        ImmutableArray<ISymbol> borrowed = [.. encoder, .. host.Members("M:Rhino.Display.DisplayPipeline.GetMetalDevice", "M:Rhino.Display.DisplayPipeline.GetMetalCommandQueue")];
        ImmutableHashSet<ITypeSymbol> fields = (host.Type("T:Rhino.Render.Fields.Field")?.GetMembers() ?? []).OfType<IMethodSymbol>()
            .Where(static method => method is { DeclaredAccessibility: Accessibility.Protected, Parameters.IsEmpty: true, ReturnsVoid: false }
                && method.Name.StartsWith("ValueAs", StringComparison.Ordinal))
            .Select(static method => method.ReturnType).ToImmutableHashSet<ITypeSymbol>(SymbolEqualityComparer.Default);

        static bool IsKnown(ITypeSymbol type)
            => type switch {
                ITypeParameterSymbol or IDynamicTypeSymbol or IErrorTypeSymbol => false,
                IArrayTypeSymbol array => IsKnown(array.ElementType),
                INamedTypeSymbol named => named.TypeArguments.All(IsKnown),
                _ => true,
            };

        static bool From(DataFlow flow, IOperation value, ImmutableArray<ISymbol> sources, Func<IInvocationOperation, bool>? accepts = null)
            => flow.ReachingDefinitions(value) is { IsEmpty: false } origins
            && origins.All(origin => origin is IInvocationOperation call && IsOneOf(call.TargetMethod, sources) && accepts?.Invoke(call) is not false);

        bool Wraps(IInvocationOperation call, ImmutableArray<ISymbol> pointers)
            => Argument(call, 0) is { } value
            && (value is IConversionOperation { OperatorMethod: var method } cast && IsOneOf(method, handles) ? cast.Operand : SkipConversions(value))
                is IInvocationOperation pointer && IsOneOf(pointer.TargetMethod, pointers);

        IEnumerable<Diagnostic> Writes(IInvocationOperation call, IOperation? target, DataFlow flow)
            => target is not null && From(flow, target, cpu, source => source.Instance is { } channel && From(flow, channel, reads))
                ? [Ignored(call, "the destination channel was opened for writing", site: target)] : [];

        AnalyzerAction.MemberReference Executed(ImmutableArray<ISymbol> targets, Func<IInvocationOperation, OperationAnalysisContext, IEnumerable<Diagnostic>> find)
            => Check<IInvocationOperation>(targets, (call, analysis) => IsQuoted(call, host) ? [] : find(call, analysis));

        return [
            Executed(host.Members("M:Rhino.Render.Fields.Field.GetValue``1"), (call, _)
                => !fields.IsEmpty && call.TargetMethod.TypeArguments is [var type] && IsKnown(type) && !fields.Contains(type)
                    ? [Ignored(call, "the requested type has a field reader. An unsupported type returns its default value", type.ToDisplayString())] : []),
            Executed(host.Members("M:Rhino.Render.PostEffects.PostEffectChannel.Commit"), (call, analysis)
                => call.Instance is { } target && From(host.Flow(analysis), target, reads)
                    ? [Ignored(call, "the channel came from GetChannelForWrite", site: target)] : []),
            Executed(host.Members("O:Rhino.Render.RenderWindow.Channel.SetValue", "O:Rhino.Render.RenderWindow.Channel.AddValue",
                "O:Rhino.Render.RenderWindow.Channel.SetValues", "O:Rhino.Render.RenderWindow.Channel.SetValuesFlipped"),
                (call, analysis) => Writes(call, call.Instance, host.Flow(analysis))),
            Executed(host.Members("M:Rhino.Render.RenderWindow.ChannelGPU.CopyTo(Rhino.Render.RenderWindow.Channel)"),
                (call, analysis) => Writes(call, Argument(call, 0), host.Flow(analysis))),
            Executed(host.Members("M:Rhino.Render.RenderWindow.ChannelGPU.Close"), (call, analysis)
                => call.Instance is { } target && From(host.Flow(analysis), target, gpu)
                    ? [Ignored(call, "the caller owns the native channel", site: target)] : []),
            Executed(host.Members("O:Rhino.Render.RenderContent.SetChild"), (call, analysis)
                => analysis.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor } && CallGraph.EnclosingFunction(call) is null
                    && call.Instance is { } receiver && host.Flow(analysis).ReachingDefinitions(receiver) is [IInstanceReferenceOperation {
                        ReferenceKind: InstanceReferenceKind.ContainingTypeInstance,
                    }] ? [Ignored(call, "the content has been constructed. Set children in Initialize")] : []),
            Executed(wraps, (call, _) => Wraps(call, borrowed)
                && call.Arguments.FirstOrDefault(argument => IsOneOf(argument.Parameter, ownership))?.Value is { ConstantValue.Value: true } owns
                    ? [Ignored(call, "the pointer was retained for transfer. The display pipeline lends its Metal objects", site: owns)] : []),
            .. host.Table(start => new ClosingPairs(start, sdk)).EndEncoding is { } end ? new[] {
                Executed([end], (call, analysis) => call.Instance is { } target
                    && From(host.Flow(analysis), target, wraps, wrapper => Wraps(wrapper, encoder))
                    ? [Ignored(call, "the caller created the encoder. The display pipeline ends its own encoding", site: target)] : []),
            } : [],
        ];
    }

    private static AnalyzerAction.MemberReference Blocks(CompilationStart host) {
        INamedTypeSymbol? definition = host.Type("T:Rhino.DocObjects.InstanceDefinition");
        ImmutableArray<ISymbol> indexes = host.Members("P:Rhino.DocObjects.InstanceDefinition.Index");
        ImmutableArray<ISymbol> removals = host.Members("O:Rhino.DocObjects.Tables.InstanceDefinitionTable.Delete", "M:Rhino.DocObjects.Tables.InstanceDefinitionTable.Purge(System.Int32)");
        ImmutableArray<IMethodSymbol> tests = GetMethods(definition, "InUse");
        ImmutableArray<IMethodSymbol> reads = GetMethods(definition, "GetReferences", "GetContainers", "UsesDefinition", "UseCount");
        ImmutableArray<ISymbol> filters = host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Where)}");
        ImmutableArray<ISymbol> copies = host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToArray)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToList)}");

        bool ChecksNesting(IOperation operation)
            => operation switch {
                IInvocationOperation test when IsOneOf(test.TargetMethod, tests) => Argument(test, 0)?.ConstantValue.Value is not 0,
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

        return Check<IInvocationOperation>(removals, (call, analysis)
            => Argument(call, 0) is { } value && ContainingBody(call).Descendants().ToImmutableArray() is var steps && !steps.Any(ChecksNesting)
                && host.Flow(analysis) is var state && Block(value, state) is { } block
                && steps.OfType<IInvocationOperation>().FirstOrDefault(test => IsOneOf(test.TargetMethod, tests) && (Filtered(state, block, test)
                    || (state.SameOrigin(test.Instance, block, static _ => true) && state.Guarded(call, (condition, outcome) => !outcome && SkipConversions(condition).Syntax == test.Syntax)))) is { } use
                ? [Ignored(call, "`InUse(2)` is also false", use.Syntax, site: value)] : []);
    }

    private static IEnumerable<AnalyzerAction> MeshReports(CompilationStart host, RhinoCommonSymbols sdk) {
        ImmutableArray<ISymbol> flags = host.Members("P:Rhino.Geometry.MeshSplitOptions.RequestOpenCutEnds", "P:Rhino.Geometry.MeshBooleanOptions.RequestReport");
        ImmutableDictionary<ISymbol, ISymbol> requests = (
            from output in host.Members("P:Rhino.Geometry.MeshSplitOptions.OpenCutEnds", "P:Rhino.Geometry.MeshBooleanOptions.UnmergedResultPairs",
                "P:Rhino.Geometry.MeshBooleanOptions.OpenResults", "P:Rhino.Geometry.MeshBooleanOptions.FailedInputPairs")
            from request in flags
            where IsSame(output.ContainingType, request.ContainingType)
            select (output, request)).ToImmutableDictionary(static row => row.output, static row => row.request, DeclarationComparer.s_shared);
        ImmutableHashSet<ISymbol> operations = [
            with(DeclarationComparer.s_shared),
            .. GetMethods(host.Type("T:Rhino.Geometry.Mesh"), "Split", "SelfSplit", "CreateBooleanUnion", "CreateBooleanDifference", "CreateBooleanIntersection", "CreateBooleanSplit")
                .Where(method => method.Parameters.Any(parameter => flags.Any(flag => IsSame(parameter.Type, flag.ContainingType)))),
        ];
        ImmutableArray<ISymbol> observers = host.Members("P:Rhino.Geometry.ReduceMeshParameters.CancelToken", "P:Rhino.Geometry.ReduceMeshParameters.ProgressReporter");
        INamedTypeSymbol? token = host.Type(typeof(CancellationToken));
        ImmutableArray<ISymbol> none = host.Members($"P:{typeof(CancellationToken).FullName}.{nameof(CancellationToken.None)}");

        static bool Uses(DataFlow flow, IInvocationOperation call, IOperation options)
            => call.Arguments.Any(argument => flow.ReachingDefinitions(argument.Value) is [var source] && source.Syntax == options.Syntax);

        IEnumerable<IInvocationOperation> Scheduled(DataFlow flow, IInvocationOperation launch)
            => from argument in launch.Arguments
               where argument.Parameter?.Type.TypeKind is TypeKind.Delegate
               from task in flow.ReachingDefinitions(argument.Value).OfType<IAnonymousFunctionOperation>()
               from call in task.Body.Descendants(InSameFunction).OfType<IInvocationOperation>()
               where operations.Contains(call.TargetMethod)
               select call;

        bool Shared(DataFlow flow, IInvocationOperation site, IOperation storage, ISymbol request) {
            bool Launch(IOperation step)
                => step is IInvocationOperation call && IsOneOf(call.TargetMethod, sdk.Backgrounds) && Scheduled(flow, call).Any(work => Uses(flow, work, storage));
            bool Joined(IOperation step)
                => step is IAwaitOperation wait && flow.ReachingDefinitions(wait.Operation, sdk.Tasks.AwaitedTask) is [var task] && Launch(task);
            return AssignedValues(flow, site, storage, request).Any(static value => value.ConstantValue.Value is true)
                && flow.Before(site, step => step.Syntax == storage.Syntax || Launch(step) || Joined(step)).Nearest.Any(Launch);
        }

        IEnumerable<Diagnostic> Concurrent(IInvocationOperation site, DataFlow flow)
            => from call in operations.Contains(site.TargetMethod) ? [site] : Scheduled(flow, site)
               from argument in call.Arguments
               from request in flags
               where IsSame(argument.Parameter?.Type, request.ContainingType) && flow.ReachingDefinitions(argument.Value) is [IObjectCreationOperation storage]
                   && !site.Syntax.Contains(storage.Syntax) && Shared(flow, site, storage, request)
               select Ignored(call, "each concurrent operation has its own report storage", argument.Value.Syntax);

        IEnumerable<Diagnostic> Unrequested(IPropertyReferenceOperation read, ISymbol request, IOperation options, DataFlow flow)
            => flow.ReachingDefinitions(options) is [IObjectCreationOperation creation]
                && (flow.Before(read, step => step is IInvocationOperation call && Uses(flow, call, creation)).Nearest switch {
                    [] => "the options are passed to a mesh operation with the report enabled",
                    var calls when calls.All(call => call is IInvocationOperation operation && operations.Contains(operation.TargetMethod)
                        && AssignedValues(flow, call, creation, request).All(static value => value.ConstantValue.Value is false)) => $"{request.Name} = true",
                    _ => null,
                }) is { } condition
                    ? [Diagnostic.Create(Descriptors.IgnoredArgument, read.Syntax.GetLocation(), creation.Syntax, read.Syntax, condition)] : [];

        bool IsObserver(IOperation value)
            => value switch {
                IDefaultValueOperation or { ConstantValue: { HasValue: true, Value: null } } => false,
                IObjectCreationOperation { Type: { } type, Arguments: [] or [{ Value.ConstantValue.Value: false }] } when IsSame(type, token) => false,
                _ => !IsOneOf(TargetSymbol(value), none),
            };

        return [
            Check<IInvocationOperation>([.. operations, .. sdk.Backgrounds], (site, analysis)
                => !operations.IsEmpty && (operations.Contains(site.TargetMethod) || site.Arguments.Any(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate))
                    ? Concurrent(site, host.Flow(analysis)) : []),
            Check<IPropertyReferenceOperation>([.. requests.Keys], (read, analysis)
                => read.Instance is { } options && ReadsOutput(read) && requests.TryGetValue(read.Property, out ISymbol? request) ? Unrequested(read, request, options, host.Flow(analysis)) : []),
            Check<IInvocationOperation>(host.Members("M:Rhino.Geometry.Mesh.Reduce(Rhino.Geometry.ReduceMeshParameters,System.Boolean)"), (call, analysis)
                => Argument(call, 0) is { } parameters && Argument(call, 1) is { } threaded && threaded.ConstantValue.Value is not false
                    && host.Flow(analysis) is var state && state.ReachingDefinitions(threaded) is { IsEmpty: false } modes && modes.All(static mode => mode.ConstantValue.Value is true)
                    && state.ReachingDefinitions(parameters) is [IObjectCreationOperation options]
                    ? from observer in observers
                      let writes = state.MemberWrites(call, options, observer)
                      where !writes.FromEntry
                      from write in writes.Nearest.OfType<ISimpleAssignmentOperation>()
                          .Where(write => state.ReachingDefinitions(write.Value) is { IsEmpty: false } values && values.All(IsObserver)).Take(1)
                      select Ignored(call, "threaded: false", write.Target.Syntax)
                    : []),
        ];
    }

    private static bool ReadsOutput(IPropertyReferenceOperation read)
        => (ExplicitParent(read) switch {
            IArrayElementReferenceOperation array => array.ArrayReference,
            IForEachLoopOperation loop => loop.Collection,
            { } use => CallGraph.Instance(use),
            _ => null,
        }) is { } content && SkipConversions(content) == read;

    private static IEnumerable<AnalyzerAction> Shapes(CompilationStart host, RhinoCommonSymbols sdk) {
        ISymbol? isPoint = host.Member("P:Rhino.Geometry.Intersect.IntersectionEvent.IsPoint");
        ISymbol? isOverlap = host.Member("P:Rhino.Geometry.Intersect.IntersectionEvent.IsOverlap");
        ISymbol? planeProjection = host.Member("M:Rhino.Geometry.Curve.ProjectToPlane(Rhino.Geometry.Curve,Rhino.Geometry.Plane)");
        ImmutableArray<ISymbol> verticalPlanes = host.Members("P:Rhino.Geometry.Plane.WorldYZ", "P:Rhino.Geometry.Plane.WorldZX");
        INamedTypeSymbol? curveConstraint = host.Type("T:Rhino.Geometry.Brep.CurveConstraint");
        ISymbol? continuityField = host.Member("F:Rhino.Geometry.Brep.CurveConstraint.Continuity");
        ImmutableArray<ISymbol> higherContinuities = continuityField is IFieldSymbol continuity
            ? [.. continuity.Type.GetMembers().Where(static level => level is IFieldSymbol { IsConst: true, Name: ['C' or 'G', '1' or '2', '_', .. var kind] }
                && kind is "continuous" or "locus_continuous")]
            : [];
        ImmutableArray<ISymbol> validityTests = host.Members("P:Rhino.Runtime.CommonObject.IsValid", "O:Rhino.Runtime.CommonObject.IsValidWithLog");
        ImmutableArray<ISymbol> legacySweeper = host.Members("P:Rhino.Geometry.SweepTwoRail.UseLegacySweeper");
        ImmutableArray<ISymbol> geometryTests = host.Members("M:Rhino.Geometry.Brep.IsValidGeometry(System.String@)");
        ImmutableArray<ISymbol> sweeps = [
            .. sdk.Sweeps.OfType<IMethodSymbol>().Where(method => legacySweeper.Any(flag => IsSame(flag.ContainingType, method.ContainingType))
                && method.Parameters is [_, _, _, var first, var second, ..] && SymbolEqualityComparer.Default.Equals(first.Type, second.Type)),
        ];

        bool IsHigherContinuity(DataFlow flow, IOperation value)
            => IsOneOf(TargetSymbol(SkipConversions(value)), higherContinuities)
            || (Variable(SkipConversions(value)) is not null && flow.ReachingDefinitions(value) is { IsEmpty: false } origins
                && origins.All(origin => IsOneOf(TargetSymbol(SkipConversions(origin)), higherContinuities)));

        IOperation? HigherContinuity(DataFlow flow, IOperation call, IOperation item)
            => flow.ReachingDefinitions(item) is [IObjectCreationOperation creation]
                ? (flow.MemberWrites(call, creation, continuityField).Nearest is { IsEmpty: false } writes
                    ? writes.OfType<ISimpleAssignmentOperation>().Select(static write => write.Value)
                    : creation.Arguments.Select(static argument => argument.Value)).FirstOrDefault(value => IsHigherContinuity(flow, value))
                : null;

        return [
            Check<IPropertyReferenceOperation>(host.Members(
                "P:Rhino.Geometry.Intersect.IntersectionEvent.OverlapA", "P:Rhino.Geometry.Intersect.IntersectionEvent.OverlapB",
                "P:Rhino.Geometry.Intersect.IntersectionEvent.PointA2", "P:Rhino.Geometry.Intersect.IntersectionEvent.PointB2"), (operation, analysis)
                => operation.Instance is { } intersection && host.Flow(analysis) is var dataFlow
                    && dataFlow.Guarded(operation, (condition, outcome) => SkipConversions(condition) is IPropertyReferenceOperation { Instance: { } tested, Property: var kind }
                        && IsSame(kind, outcome ? isPoint : isOverlap) && dataFlow.SameOrigin(tested, intersection, static _ => true))
                    ? [Ignored(operation, "the event is an overlap")]
                    : []),
            Check<IInvocationOperation>(host.Members("M:Rhino.Geometry.Curve.ClosedCurveOrientation"), (operation, analysis)
                => operation.Instance is { } curve && host.Flow(analysis) is var dataFlow
                    && dataFlow.ReachingDefinitions(curve) is { IsEmpty: false } projections
                    && projections.All(origin => origin is IInvocationOperation projection && IsSame(projection.TargetMethod, planeProjection) && Argument(projection, 1) is { } plane
                        && dataFlow.ReachingDefinitions(plane) is { IsEmpty: false } planes && planes.All(source => IsOneOf(TargetSymbol(source), verticalPlanes))
                        && (Variable(SkipConversions(plane)) is not { } variable
                            || References(plane, variable).All(static read => !IsWrite(read) && read.Parent is not IInvocationOperation
                                && !(read.Parent is IMemberReferenceOperation member && IsWrite(member)))))
                    && dataFlow.Before(operation, step => step is IInvocationOperation { Instance: { } edited, TargetMethod: var edit }
                        && OverriddenMembersAndSelf(edit).Any(sdk.Edits.Geometry.Contains)
                        && dataFlow.ReachingDefinitions(edited).Any(origin => projections.Contains(origin))).Nearest.IsEmpty
                    ? [Ignored(operation, "the projection plane is supplied", curve.Syntax)]
                    : []),
            Check<IInvocationOperation>(sweeps, (call, analysis)
                => call.Instance is { } sweeper && legacySweeper is [var legacy]
                    && Argument(call, 3) is { } rail
                    && host.Flow(analysis) is var dataFlow && dataFlow.ReachingDefinitions(sweeper) is [IObjectCreationOperation creation]
                    && AssignedValues(dataFlow, call, creation, legacy).All(static value => value.ConstantValue.Value is false)
                    ? [Ignored(call, $"{legacy.Name} = true", rail.Syntax)]
                    : []),
            .. from stage in new[] {
                   (Tests: geometryTests, Previous: host.Members("M:Rhino.Geometry.Brep.IsValidTopology(System.String@)")),
                   (Tests: host.Members("M:Rhino.Geometry.Brep.IsValidTolerancesAndFlags(System.String@)"), Previous: geometryTests),
               }
               from prerequisite in stage.Previous
               select Check<IInvocationOperation>(stage.Tests, (call, analysis)
                => call.Instance is { } brep && host.Flow(analysis) is var dataFlow
                    && ContainingBody(call).Descendants(InSameFunction).OfType<IInvocationOperation>()
                        .Where(test => IsSame(test.TargetMethod, prerequisite) && dataFlow.SameOrigin(test.Instance, brep, static _ => true)).ToImmutableArray() is var tests
                    && !tests.Any(static test => ExplicitParent(test) is IArgumentOperation) && (!tests.IsEmpty || (dataFlow.ReachingDefinitions(brep) is { IsEmpty: false } origins
                        && origins.All(origin => origin is IInvocationOperation or IObjectCreationOperation && InAssemblyOf(TargetSymbol(origin), call.TargetMethod.ContainingType))))
                    && !dataFlow.Guarded(call, (condition, outcome) => outcome && SkipConversions(condition) is var test
                        && (IsSame(TargetSymbol(test), prerequisite) || IsOneOf(TargetSymbol(test), validityTests))
                        && dataFlow.SameOrigin(CallGraph.Instance(test), brep, static _ => true))
                    ? [Ignored(call, $"`{prerequisite.Name}` returned true", brep.Syntax)]
                    : []),
            new AnalyzerAction.MemberReference(host.Members("O:Rhino.Geometry.Brep.CreateVariationalPatch"), (operation, analysis)
                => CallGraph.Arguments(operation)
                    .Where(argument => argument.Parameter?.Type is INamedTypeSymbol { TypeArguments: [var item] } && IsSame(item, curveConstraint))
                    .OrderBy(static argument => argument.Parameter?.Ordinal).Skip(1).ToImmutableArray() is { IsEmpty: false } internalConstraints
                    && host.Flow(analysis) is var dataFlow
                    ? from continuity in (
                          from curves in internalConstraints
                          from source in dataFlow.ReachingDefinitions(curves.Value)
                          from item in InitializedElements(source)
                          select HigherContinuity(dataFlow, operation, item)).OfType<IOperation>()
                      select Ignored(operation, "the curve is an edge constraint. Internal curves constrain position", site: continuity)
                    : []),
        ];
    }

    private static IEnumerable<AnalyzerAction> Transforms(CompilationStart host) {
        ISymbol? lowCorner = host.Member("P:Rhino.Geometry.BoundingBox.Min");
        ISymbol? highCorner = host.Member("P:Rhino.Geometry.BoundingBox.Max");
        ImmutableArray<ISymbol> pointProducts = host.Members("M:Rhino.Geometry.Transform.op_Multiply(Rhino.Geometry.Transform,Rhino.Geometry.Point3d)");
        INamedTypeSymbol? planeType = host.Type("T:Rhino.Geometry.Plane");
        ImmutableArray<ISymbol> planeTransforms = host.Members("M:Rhino.Geometry.Plane.Transform(Rhino.Geometry.Transform)");
        ImmutableArray<ISymbol> mirrors = host.Members("O:Rhino.Geometry.Transform.Mirror");
        ImmutableArray<ISymbol> distances = host.Members("M:Rhino.Geometry.Point3d.DistanceTo(Rhino.Geometry.Point3d)");
        ImmutableArray<ISymbol> pointTransforms = host.Members("M:Rhino.Geometry.Point3d.Transform(Rhino.Geometry.Transform)");
        ImmutableArray<ISymbol> rigidTypes = host.Members(
            "T:Rhino.Geometry.Curve", "T:Rhino.Geometry.ArcCurve", "T:Rhino.Geometry.PolyCurve", "T:Rhino.Geometry.Surface", "T:Rhino.Geometry.RevSurface");
        ImmutableArray<ISymbol> distortions = host.Members(
            "O:Rhino.Geometry.Transform.Shear", "O:Rhino.Geometry.Transform.PlanarProjection", "O:Rhino.Geometry.Transform.ProjectAlong");
        ImmutableArray<ISymbol> axisChanges = [
            .. mirrors, .. distortions,
            .. host.Members("O:Rhino.Geometry.Transform.Rotation", "O:Rhino.Geometry.Transform.RotationZYX", "O:Rhino.Geometry.Transform.RotationZYZ",
                "O:Rhino.Geometry.Transform.PlaneToPlane", "O:Rhino.Geometry.Transform.ChangeBasis", "O:Rhino.Display.RhinoViewport.GetTransform"),
        ];
        ImmutableArray<ISymbol> planeScales = host.Members("M:Rhino.Geometry.Transform.Scale(Rhino.Geometry.Plane,System.Double,System.Double,System.Double)");
        ImmutableArray<ISymbol> deformability = host.Members("M:Rhino.Geometry.GeometryBase.MakeDeformable", "P:Rhino.Geometry.GeometryBase.IsDeformable");

        (IOperation Transform, IOperation Box)? TransformedCorner(DataFlow flow, IOperation value, ISymbol? corner)
            => flow.ReachingDefinitions(value) is [IBinaryOperation { OperatorMethod: { } product, LeftOperand: var transform, RightOperand: var point }] && IsOneOf(product, pointProducts)
                && flow.ReachingDefinitions(point) is [IPropertyReferenceOperation { Property: var read, Instance: { } box }] && IsSame(read, corner) ? (transform, box) : null;

        bool IsWorldDistance(IOperation origin, DataFlow flow) {
            bool IsMoved(IOperation end)
                => flow.ReachingDefinitions(end).Any(static point => point is IBinaryOperation)
                || !flow.Before(origin, step => step is IInvocationOperation { Instance: { } moved, TargetMethod: var method } && IsOneOf(method, pointTransforms)
                    && IsSame(Variable(SkipConversions(moved)), Variable(SkipConversions(end)))).Nearest.IsEmpty;
            return origin is IInvocationOperation { Instance: { } first } distance && IsOneOf(distance.TargetMethod, distances)
                && Argument(distance, 0) is { } second && !IsMoved(first) && !IsMoved(second);
        }

        static bool Uneven(DataFlow flow, IInvocationOperation scale)
            => scale.Arguments.Where(static argument => argument.Parameter?.Ordinal is > 0)
                .Select(argument => flow.ReachingDefinitions(argument.Value) is [var value] ? ConstantNumber(value) : null)
                .OfType<double>().Distinct().Skip(1).Any();

        return [
            Check<IObjectCreationOperation>(host.Members("M:Rhino.Geometry.BoundingBox.#ctor(Rhino.Geometry.Point3d,Rhino.Geometry.Point3d)"), (box, analysis)
                => Argument(box, 0) is { } low && Argument(box, 1) is { } high && host.Flow(analysis) is var dataFlow
                    && TransformedCorner(dataFlow, low, lowCorner) is { } minimum && TransformedCorner(dataFlow, high, highCorner) is { } maximum
                    && dataFlow.SameOrigin(minimum.Transform, maximum.Transform, static _ => true) && dataFlow.SameOrigin(minimum.Box, maximum.Box, static _ => true)
                    && dataFlow.ReachingDefinitions(minimum.Transform).Any(origin => origin is IParameterReferenceOperation || IsOneOf(TargetSymbol(origin), axisChanges))
                    ? [Ignored(box, "the transform keeps the axes. `BoundingBox.Transform` bounds all eight corners", site: low)]
                    : []),
            new AnalyzerAction.MemberReference(host.Members(
                "O:Rhino.DocObjects.Tables.ObjectTable.AddClippingPlane", "O:Rhino.FileIO.File3dmObjectTable.AddClippingPlane",
                "O:Rhino.Geometry.HiddenLineDrawingParameters.AddClippingPlane", "M:Rhino.Geometry.ClippingPlaneSurface.#ctor(Rhino.Geometry.Plane)"), (operation, analysis)
                => CallGraph.Arguments(operation).FirstOrDefault(argument => IsSame(argument.Parameter?.Type, planeType))?.Value is { } clip
                    && Variable(SkipConversions(clip)) is { } plane && host.Flow(analysis) is var dataFlow
                    && dataFlow.Before(operation, step => AssignedVariables(step).Contains(plane, SymbolEqualityComparer.Default)
                        || (step is IInvocationOperation or ISimpleAssignmentOperation
                            && CallGraph.Instance(step is ISimpleAssignmentOperation { Target: var target } ? target : step) is { } edited
                            && IsSame(Variable(SkipConversions(edited)), plane))).Nearest is { IsEmpty: false } edits
                    && edits.All(edit => edit is IInvocationOperation move && IsOneOf(move.TargetMethod, planeTransforms) && Argument(move, 0) is { } transform
                        && dataFlow.ReachingDefinitions(transform) is { IsEmpty: false } origins && origins.All(origin => IsOneOf(TargetSymbol(origin), mirrors)))
                    ? [Ignored(operation, "the mirrored plane is flipped, as `Plane.Transform` rebuilds its normal from the mirrored axes", site: clip)]
                    : []),
            new AnalyzerAction.MemberReference(host.Members("M:Rhino.UI.RotationGripUserInterfaceObject.#ctor(Rhino.Geometry.Plane,System.Double)"), (operation, analysis)
                => Argument(operation, 1) is { } radius && SkipConversions(radius) is not ILiteralOperation && host.Flow(analysis) is var dataFlow
                    && dataFlow.ReachingDefinitions(radius).Any(origin => IsWorldDistance(origin, dataFlow))
                    ? [Ignored(operation, "the distance is in pixels", site: radius)]
                    : []),
            Check<IInvocationOperation>(host.Members("M:Rhino.Geometry.GeometryBase.Transform(Rhino.Geometry.Transform)"), (call, analysis)
                => call.Instance is { } shape && IsOneOf(SkipConversions(shape).Type, rigidTypes) && Argument(call, 0) is { } transform
                    && host.Flow(analysis) is var dataFlow
                    && dataFlow.ReachingDefinitions(transform) is { IsEmpty: false } origins
                    && origins.All(origin => IsOneOf(TargetSymbol(origin), distortions)
                        || (origin is IInvocationOperation scale && IsOneOf(scale.TargetMethod, planeScales) && Uneven(dataFlow, scale)))
                    && dataFlow.ReachingDefinitions(shape) is { IsEmpty: false } shapes && shapes.All(origin => IsOneOf(origin.Type, rigidTypes))
                    && dataFlow.Before(call, step => IsOneOf(TargetSymbol(step), deformability)
                        && dataFlow.SameOrigin(CallGraph.Instance(step), shape, static _ => true)).Nearest.IsEmpty
                    ? [Ignored(call, "the geometry is deformable. An arc or a revolution needs its NURBS form", site: transform)]
                    : []),
        ];
    }
}
