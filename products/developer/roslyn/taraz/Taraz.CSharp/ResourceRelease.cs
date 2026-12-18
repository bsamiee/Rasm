using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Ownership(CompilationStart host) {
    private readonly RuntimeSymbols _runtime = host.Table(static held => new RuntimeSymbols(held));
    private readonly LanguageExtSymbols _package = host.Table(static held => new LanguageExtSymbols(held));
    private readonly ImmutableArray<ISymbol> _allocating = host.Members(
        "P:Rhino.Display.RhinoViewport.DisplayMode", "O:Rhino.Display.DisplayModeDescription.GetDisplayMode", "O:Rhino.Display.DisplayModeDescription.FindByName",
        "P:Rhino.RhinoDoc.AnimationProperties", "P:Rhino.RhinoDoc.EarthAnchorPoint", "O:Rhino.RhinoDoc.GetMeshingParameters", "O:Rhino.FileIO.File3dm.ReadEarthAnchorPoint",
        "P:Rhino.DocObjects.ObjectAttributes.CustomMeshingParameters", "P:Rhino.DocObjects.DimensionStyle.DimensionScaleValue", "P:Rhino.DocObjects.Texture.FileReference",
        "P:Rhino.Geometry.MeshingParameters.Coarse", "P:Rhino.Geometry.MeshingParameters.Default", "P:Rhino.Geometry.MeshingParameters.DefaultAnalysisMesh",
        "P:Rhino.Geometry.MeshingParameters.FastRenderMesh", "P:Rhino.Geometry.MeshingParameters.Minimal", "P:Rhino.Geometry.MeshingParameters.QualityRenderMesh",
        "P:Rhino.Geometry.MeshingParameters.Smooth", "O:Rhino.Geometry.MeshingParameters.DocumentCurrentSetting",
        "O:Rhino.Render.RenderContentType.NewContentFromTypeId", "O:Rhino.Render.RenderContentType.NewRenderContent", "O:Rhino.Render.RenderContent.LoadFromFile",
        "O:Rhino.Render.RenderContent.MakeCopy", "O:Rhino.Render.RenderContent.MakeGroupInstance", "O:Rhino.Render.RenderContent.Edit",
        "O:Rhino.Render.RenderMaterial.CreateBasicMaterial", "O:Rhino.Render.RenderMaterial.FromMaterial", "O:Rhino.Render.RenderTexture.NewBitmapTexture",
        "O:Rhino.Render.RenderEnvironment.NewBasicEnvironment");
    private readonly ImmutableArray<ISymbol> _wrapping = host.Members("O:ObjCRuntime.Runtime.GetINativeObject");
    private readonly ImmutableArray<ISymbol> _opening = host.Members(
        "O:System.IO.File.Open", "O:System.IO.File.OpenRead", "O:System.IO.File.OpenWrite", "O:System.IO.File.OpenText", "O:System.IO.File.Create", "O:System.IO.File.CreateText",
        "O:System.IO.File.AppendText");
    private readonly ImmutableArray<ISymbol> _outputs = host.Members(
        "O:Rhino.Geometry.Brep.TryGetExtrusion", "O:Rhino.Geometry.Surface.TryGetExtrusion", "O:Rhino.Geometry.MeshExtruder.ExtrudedMesh",
        "O:Rhino.Runtime.NamedParametersEventArgs.TryGetMeshParameters", "O:Rhino.Render.RenderPrimitiveList.TryGetPlane",
        "O:Rhino.Input.RhinoGet.GetInterpolatedCurveOnSurface", "O:Rhino.Input.Custom.GetCylinder.Get", "O:Rhino.Input.Custom.GetEllipse.Get",
        "O:Rhino.Input.Custom.GetEllipsoid.Get", "O:Rhino.Input.Custom.GetEllipsoid.GetMesh", "O:Rhino.Input.Custom.GetTruncatedCone.Get",
        "O:Rhino.Input.Custom.GetTruncatedCone.GetMesh");
    private readonly ImmutableArray<ISymbol> _refusing = host.Members("O:Rhino.DocObjects.RhinoObject.EnableCustomGrips");
    private readonly ImmutableArray<ISymbol> _closing = host.Members(
        $"O:{typeof(Stream).FullName}.{nameof(Stream.Close)}", $"O:{typeof(TextReader).FullName}.{nameof(TextReader.Close)}",
        $"O:{typeof(TextWriter).FullName}.{nameof(TextWriter.Close)}", $"O:{typeof(BinaryReader).FullName}.{nameof(BinaryReader.Close)}",
        $"O:{typeof(BinaryWriter).FullName}.{nameof(BinaryWriter.Close)}", $"O:{typeof(WaitHandle).FullName}.{nameof(WaitHandle.Close)}",
        "O:System.Runtime.InteropServices.SafeHandle.Close", "O:System.Diagnostics.Process.Close", "O:System.Net.Sockets.Socket.Close", "O:System.Net.Sockets.TcpClient.Close",
        "O:System.Data.Common.DbConnection.Close", "O:System.Data.Common.DbDataReader.Close", "O:System.Xml.XmlReader.Close", "O:System.Xml.XmlWriter.Close");
    private readonly ImmutableArray<ISymbol> _ignoring = host.Members("O:LanguageExt.Prelude.ignore");
    private readonly ImmutableArray<INamedTypeSymbol> _unowned = [
        .. host.Members(
            $"T:{typeof(MemoryStream).FullName}", $"T:{typeof(StringReader).FullName}", $"T:{typeof(StringWriter).FullName}", "T:Eto.Forms.Window", "T:System.Windows.Forms.Form")
            .OfType<INamedTypeSymbol>(),
    ];
    private readonly ImmutableArray<INamedTypeSymbol> _tasks = [
        .. host.Members(
            $"T:{typeof(Task).FullName}", $"T:{typeof(Task<>).FullName}", "T:System.Threading.Tasks.ValueTask", "T:System.Threading.Tasks.ValueTask`1").OfType<INamedTypeSymbol>(),
    ];
    private readonly ImmutableArray<INamedTypeSymbol> _carriers = [
        .. host.Members("T:LanguageExt.Option`1", "T:LanguageExt.Fin`1", "T:LanguageExt.Either`2", "T:LanguageExt.Validation`2").OfType<INamedTypeSymbol>(),
    ];

    // --- [CREATION]

    internal bool Allocates(IOperation value)
        => value switch {
            IPropertyReferenceOperation { Property: var property } => IsOneOf(property, _allocating) && !IsWriteOnly(value),
            IInvocationOperation { TargetMethod: var method } => IsOneOf(method, _allocating)
                || (IsOneOf(method, _wrapping) && method.TypeArguments is [{ TypeKind: TypeKind.Interface }]),
            _ => false,
        };

    internal bool Opens(IOperation value)
        => value switch {
            IObjectCreationOperation { Type: var type } => _runtime.Releasing(type),
            IInvocationOperation { TargetMethod: var method } => IsOneOf(method, _opening),
            _ => false,
        };

    internal bool Unowned(ITypeSymbol? type) => BaseTypesAndSelf(type).Any(held => IsOneOf(held, _unowned));

    internal bool Makes(IOperation value, CancellationToken token)
        => TraverseBreadthFirst([value], held => held is IInvocationOperation { TargetMethod: var factory } && IsNonVirtual(factory) && _runtime.Releasing(factory.ReturnType)
                && Block(Body(factory, token)) is { } block && SingleOperation(block) is { } returned ? [returned] : [])
            .Any(held => Opens(held) || Allocates(held));

    internal IOperation? Body(IMethodSymbol method, CancellationToken token)
        => SymbolEqualityComparer.Default.Equals(method.ContainingAssembly, host.Compilation.Assembly) && method.OriginalDefinition.DeclaringSyntaxReferences is [var declared]
            ? host.Operation(declared.GetSyntax(token), token) : null;

    internal static IBlockOperation? Block(IOperation? body)
        => body switch {
            IMethodBodyBaseOperation { BlockBody: var block, ExpressionBody: var expression } => block ?? expression,
            ILocalFunctionOperation { Body: var block } => block,
            _ => body as IBlockOperation,
        };

    // --- [RELEASE]

    internal bool Releases(IMethodSymbol method) => OverridesOrImplements(method, contract => IsOneOf(contract, _runtime.Releases) || IsOneOf(contract, _closing));

    internal bool Lost(IOperation value, CancellationToken token) => TraverseBreadthFirst<IOperation?>([value], held => held is null ? [] : Followed(held, token)).All(static held => held is not null);

    internal bool Stored(IOperation value, CancellationToken token)
        => ExplicitParent(value) switch {
            ISimpleAssignmentOperation { Target: IMemberReferenceOperation { Member: var target } } => !IsOneOf(target, _allocating),
            ISimpleAssignmentOperation { Target: IArrayElementReferenceOperation } or ICollectionExpressionOperation or IArrayInitializerOperation => true,
            IArgumentOperation => !Lost(value, token),
            _ => false,
        };

    internal bool Abandons(IArgumentOperation output, Func<DataFlow> flow, CancellationToken token)
        => output is { Parameter: { RefKind: RefKind.Out, Type: var type }, Parent: IInvocationOperation { TargetMethod: var method } call }
        && IsOneOf(method, _outputs) && _runtime.Releasing(type) && (output.Value is IDeclarationExpressionOperation { Expression: var declared } ? declared : output.Value) switch {
            IDiscardOperation => true,
            ILocalReferenceOperation { Local: var local } => References(call, local).Where(read => !IsWrite(read) && !Lost(read, token)).ToImmutableArray() is var moved
                && moved.All(read => ContainingBody(read) == ContainingBody(call))
                && flow().Exits(call, moved.Contains, rejected: (condition, outcome) => IsSame(Present(condition, !outcome), local)),
            _ => false,
        };

    internal IOperation? Refused(IArgumentOperation given, Func<DataFlow> flow, CancellationToken token)
        => given is { Value: var value, Parent: IInvocationOperation { TargetMethod: var taker } call } && IsOneOf(taker, _refusing) && flow() is var held
        && held.ReachingDefinitions(value) is [var made] && Makes(made, token) && (made is not IObjectCreationOperation || IsInside<IAnonymousFunctionOperation>(made))
        && SkipConversions(value) is var passed && (passed is not ILocalReferenceOperation { Local: { IsUsing: var released } local } ? passed == made
            : !released && References(call, local).Where(read => read != passed && !IsWrite(read) && !Lost(read, token)).ToImmutableArray() is var moved
                && moved.All(read => ContainingBody(read) == ContainingBody(call)) && held.Before(call, moved.Contains).Nearest.IsEmpty
                && held.Exits(call, moved.Contains, rejected: (tested, accepted) => accepted && tested == call)) ? made : null;

    internal static ISymbol? Present(IOperation condition, bool outcome)
        => SkipConversions(condition) switch {
            IIsPatternOperation { Value: var value, Pattern: var pattern } when outcome && !Admits(pattern) => ReferencedSymbol(value),
            IIsPatternOperation { Value: var value, Pattern: IConstantPatternOperation { Value: var constant } } when !outcome && Absent(constant) => ReferencedSymbol(value),
            IBinaryOperation { OperatorKind: var kind and (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals), LeftOperand: var left, RightOperand: var right }
                when outcome == (kind is BinaryOperatorKind.NotEquals) && (Absent(left) || Absent(right)) => ReferencedSymbol(Absent(right) ? left : right),
            _ => null,
        };

    private static bool Admits(IPatternOperation pattern)
        => pattern switch {
            IConstantPatternOperation { Value: var constant } => Absent(constant),
            INegatedPatternOperation { Pattern: var negated } => !Admits(negated),
            IDeclarationPatternOperation { MatchesNull: var matches } => matches,
            ITypePatternOperation or IRecursivePatternOperation => false,
            _ => true,
        };

    private static bool Absent(IOperation value) => IsNullConstant(SkipConversions(value));

    // --- [USES]

    private IEnumerable<IOperation?> Followed(IOperation value, CancellationToken token)
        => ExplicitParent(value) switch {
            IInvocationOperation call when Carried(value.Type) => Projected(call, token),
            IInvocationOperation call when Settled(call.Type) && !Releases(call.TargetMethod) => [],
            IMemberReferenceOperation read when IsWriteOnly(read) || Settled(read.Type) => [],
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null } or INameOfOperation => [],
            IExpressionStatementOperation when value is IAssignmentOperation || Allocates(value) => [],
            IConditionalAccessOperation access when SkipConversions(access.Operation) == value
                => access.WhenNotNull.DescendantsAndSelf().OfType<IConditionalAccessInstanceOperation>().Take(1),
            (IConditionalAccessOperation or ICoalesceOperation or IConditionalOperation) and var choice => [choice],
            ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation choice } => [choice],
            IConversionOperation cast when Carried(cast.Type) || _runtime.Releasing(cast.Type) => [cast],
            IIsPatternOperation { Pattern: var pattern } => Bound(value, [pattern]),
            (ISwitchExpressionOperation or ISwitchOperation) and var choice when SwitchArms(choice) is (_, var arms) => Bound(value, arms.Select(static arm => arm.Test)),
            IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: { IsUsing: false, RefKind: RefKind.None } local } } => Read(value, local).DefaultIfEmpty(),
            ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var copied } } assigned when IsOneOf(copied, _allocating) => [assigned],
            IArgumentOperation { Parameter: { } parameter, Parent: var taker } => Passed(value, parameter, taker, token),
            _ => [null],
        };

    private IEnumerable<IOperation?> Bound(IOperation value, IEnumerable<IOperation?> tests)
        => from pattern in tests.OfType<IPatternOperation>()
           from part in pattern.DescendantsAndSelf()
           from local in AssignedVariables(part)
           where !Settled(MemberType(local))
           from read in Read(value, local)
           select read;

    private static IEnumerable<IOperation?> Read(IOperation within, ISymbol variable) => References(within, variable).Select(static read => IsWrite(read) ? null : read);

    private IEnumerable<IOperation?> Passed(IOperation value, IParameterSymbol parameter, IOperation? taker, CancellationToken token)
        => taker switch {
            IInvocationOperation { TargetMethod: var method } when IsOneOf(method, _ignoring) => [],
            IInvocationOperation call when Carried(value.Type) && InAssemblyOf(call.TargetMethod, _package.Option) => Projected(call, token),
            IInvocationOperation call when Carried(call.Type) && InAssemblyOf(call.TargetMethod, _package.Option) && parameter.OriginalDefinition.Type is ITypeParameterSymbol => [call],
            _ => Taken(parameter.OriginalDefinition, token),
        };

    private IEnumerable<IOperation?> Taken(IParameterSymbol parameter, CancellationToken token)
        => parameter is { RefKind: RefKind.None, ContainingSymbol: IMethodSymbol taker } && IsNonVirtual(taker) && Body(taker, token) is { } body ? Read(body, parameter) : [null];

    private IEnumerable<IOperation?> Projected(IInvocationOperation call, CancellationToken token)
        => call.Arguments.Where(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate).SelectMany(argument => SkipConversions(argument.Value) switch {
            IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Symbol: var function } } => Given(function, token),
            IDelegateCreationOperation { Target: IMethodReferenceOperation { Method: var function } } => Given(function, token),
            _ => [null],
        }).Concat(Carried(call.Type) || _runtime.Releasing(call.Type) ? [call] : Holds(call.Type) ? [null] : []);

    private IEnumerable<IOperation?> Given(IMethodSymbol function, CancellationToken token)
        => function.Parameters.Where(parameter => Holds(parameter.Type)).SelectMany(parameter => Taken(parameter.OriginalDefinition, token));

    private bool Carried(ITypeSymbol? type) => IsOneOf(type, _carriers) && Holds(type);

    internal bool Holds(ITypeSymbol? type)
        => type switch {
            null => false,
            ITypeParameterSymbol or IDynamicTypeSymbol or { SpecialType: SpecialType.System_Object } => true,
            IArrayTypeSymbol array => Holds(array.ElementType),
            INamedTypeSymbol named => _runtime.Releasing(named) || named.TypeArguments.Any(Holds),
            _ => false,
        };

    private bool Settled(ITypeSymbol? type) => Scalar(type) || (type is INamedTypeSymbol task && IsOneOf(task, _tasks) && task.TypeArguments.All(Scalar));

    private static bool Scalar(ITypeSymbol? type)
        => type is { SpecialType: SpecialType.System_Void or SpecialType.System_String } or { IsUnmanagedType: true } or { IsValueType: true, SpecialType: not SpecialType.None };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RetriedEffectRule() : CompilationStartAnalyzer(Descriptors.RetriedEffect) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Effects effects = host.Table(static held => new Effects(held));
        return [new AnalyzerAction.CompilationEnd(() => new Retries(effects))];
    }

    private static bool Owned(ISymbol variable, ISymbol body, ISymbol root)
        => variable is ILocalSymbol { RefKind: RefKind.None } or IParameterSymbol && ContainingSymbols(variable).Skip(1).Any(scope => IsSame(scope, body) || IsSame(scope, root));

    private static bool Retained(IOperation origin) => origin is IFieldReferenceOperation or IPropertyReferenceOperation;

    // --- [MODELS]

    private readonly record struct Effect(SyntaxReference Site, ImmutableArray<ISymbol> Variables, bool Unless) {
        internal static Effect Always(IOperation found) => new(found.Syntax.GetReference(), [], Unless: true);

        internal bool Leaves(ISymbol body, ISymbol root) => Unless ? !Variables.Any(variable => Owned(variable, body, root)) : Variables.Any(variable => !Owned(variable, body, root));
    }

    // --- [TABLES]

    private sealed class Effects(CompilationStart host) {
        private readonly RuntimeSymbols _runtime = host.Table(static held => new RuntimeSymbols(held));
        private readonly INamedTypeSymbol? _unit = host.Table(static held => new LanguageExtSymbols(held)).Unit;
        private readonly INamedTypeSymbol? _failure = host.Type(typeof(Exception));
        private readonly INamedTypeSymbol? _throwing = host.Type("T:System.Diagnostics.CodeAnalysis.DoesNotReturnAttribute");
        private readonly INamedTypeSymbol? _asserting = host.Type("T:System.Diagnostics.CodeAnalysis.DoesNotReturnIfAttribute");
        private readonly ImmutableArray<ISymbol> _rooting = host.Members($"O:{typeof(GC).FullName}.{nameof(GC.KeepAlive)}");

        internal CompilationStart Host { get; } = host;

        internal Mutations Mutations { get; } = host.Table(static held => new Mutations(held));

        internal IEnumerable<(IArgumentOperation Argument, ISymbol Called)> Retried(IOperation found)
            => TargetSymbol(found) is { } called
                ? (found is IInvocationOperation call && Mutations.Transition(call) is not null
                        ? call.Arguments.Where(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate)
                        : [])
                    .Concat(Mutations.Factories(found)).Distinct().Select(argument => (argument, called))
                : [];

        internal IEnumerable<IOperation> Eager(IArgumentOperation argument)
            => argument is { Parent: IInvocationOperation { TargetMethod: var method } }
            && (method.ReturnType.SpecialType is SpecialType.System_Boolean || SymbolEqualityComparer.Default.Equals(method.ReturnType, argument.Parameter?.Type)
                || method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate))
                ? Evaluated(argument.Value).Where(Creates)
                : [];

        internal Effect? Classified(IOperation found, OperationAnalysisContext analysis)
            => found switch {
                _ when Creates(found) && ExplicitParent(found) is not (IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol.IsUsing: true } }
                    or IUsingOperation) => Effect.Always(found),
                IInvocationOperation { TargetMethod: { ReturnsByRef: false, ReturnsByRefReadonly: false } } call
                    when call.Arguments.Where(static argument => argument.Parameter?.RefKind is RefKind.Ref or RefKind.Out).ToImmutableArray() is { IsEmpty: false } passed
                    => Kept(found, passed.Select(static argument => argument.Value)),
                IExpressionStatementOperation { Operation: IInvocationOperation call } => (call.TargetMethod.IsExtensionMethod ? Receiver(call) : call.Instance) switch {
                    { } receiver => Outside(found, receiver, analysis),
                    null when Followed(call.TargetMethod) || Checks(call.TargetMethod) => null,
                    null => new Effect(found.Syntax.GetReference(), [
                        .. call.Arguments.Where(static argument => argument.Parameter is { RefKind: RefKind.Ref or RefKind.Out } or { Type.TypeKind: TypeKind.Array })
                            .Select(argument => Inner(argument.Value, analysis)).OfType<ISymbol>(),
                    ], Unless: true),
                },
                IExpressionStatementOperation { Operation: IAssignmentOperation { Target: var target } } => Kept(found, [target]),
                IExpressionStatementOperation { Operation: IIncrementOrDecrementOperation { Target: var target } } => Kept(found, [target]),
                IAssignmentOperation {
                    Parent: not (IExpressionStatementOperation or IObjectOrCollectionInitializerOperation or IAnonymousObjectCreationOperation), Target: var target,
                } => Kept(found, [target]),
                IVariableDeclaratorOperation { Initializer.Value: var value, Symbol: var declared }
                    when SkipConversions(value) is IInvocationOperation or IAwaitOperation && (declared.Name is "_" || IsSame(declared.Type, _unit)) => Effect.Always(found),
                _ => null,
            };

        private static Effect Kept(IOperation found, IEnumerable<IOperation> targets)
            => targets.SelectMany(Targets).ToImmutableArray() is var held && held.Contains(null)
                ? Effect.Always(found)
                : new Effect(found.Syntax.GetReference(), [.. held.OfType<ISymbol>()], Unless: false);

        private static IEnumerable<ISymbol?> Targets(IOperation target)
            => SkipConversions(target) switch {
                IDeclarationExpressionOperation { Expression: var declared } => Targets(declared),
                ITupleOperation { Elements: var elements } => elements.SelectMany(Targets),
                IDiscardOperation or IInterpolatedStringHandlerCreationOperation => [],
                IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } member
                    when ContainingBody(member) is IConstructorBodyOperation
                        or IMethodBodyOperation { Syntax: AccessorDeclarationSyntax { RawKind: (int)SyntaxKind.InitAccessorDeclaration } } => [],
                var held => [Variable(held)],
            };

        private Effect Outside(IOperation found, IOperation receiver, OperationAnalysisContext analysis)
            => Variable(SkipConversions(receiver)) is { } variable && ReachingDefinitions(SkipConversions(receiver), analysis) is var origins && !origins.Any(Retained)
                ? new Effect(found.Syntax.GetReference(), [variable, .. origins.Select(Variable).OfType<ISymbol>()], Unless: false)
                : Effect.Always(found);

        private ISymbol? Inner(IOperation value, OperationAnalysisContext analysis)
            => SkipConversions(value) switch {
                IDeclarationExpressionOperation { Expression: var declared } => Variable(declared),
                var held when Variable(held) is { } variable && !ReachingDefinitions(held, analysis).Any(Retained) => variable,
                _ => null,
            };

        private ImmutableArray<IOperation> ReachingDefinitions(IOperation value, OperationAnalysisContext analysis)
            => value is ILocalReferenceOperation ? Host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(value) : [];

        private bool Creates(IOperation found)
            => found switch {
                IObjectCreationOperation { Type: var type } => _runtime.Releasing(type),
                IInvocationOperation { TargetMethod: var method } => _runtime.Releasing(method.ReturnType)
                    || (_runtime.Imported(method) && method.ReturnType.SpecialType is SpecialType.System_IntPtr),
                _ => false,
            };

        private bool Checks(IMethodSymbol method)
            => IsOneOf(method, _rooting) || FindAttribute(method, _throwing) is not null || method.Parameters.Any(parameter => FindAttribute(parameter, _asserting) is not null)
                || BaseTypesAndSelf(method.ContainingType).Any(type => IsSame(type, _failure));

        private static bool Followed(IMethodSymbol method) => method.IsStatic && IsInSource(method) && !method.IsExtern && method is not { IsPartialDefinition: true, PartialImplementationPart: null };

        private static IEnumerable<IOperation> Evaluated(IOperation value)
            => value.ChildOperations.Where(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).SelectMany(Evaluated).Prepend(value);
    }

    // --- [SERVICES]

    private sealed class Retries(Effects effects) : CompilationAnalyzer {
        private static readonly ImmutableArray<OperationKind> s_kinds = [
            .. CallGraph.s_kinds, OperationKind.ExpressionStatement, OperationKind.SimpleAssignment, OperationKind.CompoundAssignment, OperationKind.CoalesceAssignment,
            OperationKind.DeconstructionAssignment, OperationKind.Increment, OperationKind.Decrement, OperationKind.VariableDeclarator,
        ];

        private readonly CallGraph _graph = effects.Host.Table(static held => new CallGraph(held));
        private readonly ConcurrentDictionary<ISymbol, ConcurrentQueue<Effect>> _effects = new(SymbolEqualityComparer.Default);
        private readonly ConcurrentQueue<(Location Site, string Called, ImmutableArray<IMethodSymbol> Roots)> _retried = new();
        private readonly ConcurrentQueue<(Location Site, string Called, SyntaxReference Effect)> _eager = new();

        private Effects Effects { get; } = effects;

        internal override ImmutableArray<OperationKind> Kinds => s_kinds;

        internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
            ImmutableArray<(IArgumentOperation Argument, ISymbol Called)> retried = [.. Effects.Retried(found)];
            if (CallGraph.s_kinds.Contains(found.Kind)) _graph.See(found, analysis);

            if (Effects.Classified(found, analysis) is { } effect) Queued(CallGraph.Caller(found, analysis)).Enqueue(effect);

            foreach ((IArgumentOperation argument, ISymbol called) in retried.Where(static row => row.Argument.Parameter?.Type.TypeKind is TypeKind.Delegate))
                _retried.Enqueue((argument.Syntax.GetLocation(), DisplayName(called), [.. _graph.Targets(argument.Value, analysis)]));

            foreach ((IArgumentOperation argument, IOperation made, ISymbol called) in
                from row in retried
                where row.Argument.Parameter?.Type.TypeKind is not TypeKind.Delegate
                from made in Effects.Eager(row.Argument).Take(1)
                select (row.Argument, made, row.Called))
                _eager.Enqueue((argument.Syntax.GetLocation(), DisplayName(called), made.Syntax.GetReference()));
        }

        internal override void End(CompilationAnalysisContext end) {
            foreach (Diagnostic finding in Findings(end.CancellationToken)) end.ReportDiagnostic(finding);
        }

        private IEnumerable<Diagnostic> Findings(CancellationToken token)
            => _eager.Select(row => Diagnostic.Create(Descriptors.RetriedEffect, row.Site, row.Called, row.Effect.GetSyntax(token)))
                .Concat(
                    from row in _retried
                    from site in row.Roots.Select(CallGraph.Node).SelectMany(Repeated).Take(1)
                    select Diagnostic.Create(Descriptors.RetriedEffect, row.Site, row.Called, site.GetSyntax(token)));

        private IEnumerable<SyntaxReference> Repeated(ISymbol root) => Direct(root).Concat(_graph.Reached([root], Dispatched, Effects.Mutations.Defers).Select(static row => row.Site));

        private IEnumerable<SyntaxReference> Direct(ISymbol root)
            => Queued(root).Where(effect => effect.Leaves(root, root)).Select(static effect => effect.Site).OrderBy(static site => site.Span.Start)
                .Concat(_graph.Reached([root], IsInSource, Effects.Mutations.Defers)
                    .Where(row => row.Bodies.Any(body => Queued(body).Any(effect => effect.Leaves(body, root)))).Select(static row => row.Site));

        private bool Dispatched(ISymbol member)
            => member is IMethodSymbol { IsAbstract: true } && IsInSource(member) && _graph.Implementations([member]).ToImmutableArray() is { IsEmpty: false } bodies
                && bodies.All(row => Direct(CallGraph.Node(row.Method)).Any());

        private ConcurrentQueue<Effect> Queued(ISymbol body) => _effects.GetOrAdd(body, static _ => new());
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TeardownConstructionRule() : CompilationStartAnalyzer(Descriptors.TeardownConstruction) {
    private const string Test = "test `IsValueCreated` first";

    private const string Keep = "keep the value in a field the release can test";

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Releases releases = host.Table(static held => new Releases(held));
        return [
            new AnalyzerAction.SymbolStart(scope => {
                Teardown teardown = new(host, releases);
                scope.RegisterOperationAction(teardown.Read, OperationKind.PropertyReference);
                scope.RegisterSymbolEndAction(teardown.Close);
            }),
        ];
    }

    // --- [TABLES]

    private sealed record Releases(CompilationStart Host) {
        private readonly RuntimeSymbols _runtime = Host.Table(static held => new RuntimeSymbols(held));
        private readonly LanguageExtSymbols _package = Host.Table(static held => new LanguageExtSymbols(held));

        internal ImmutableArray<ISymbol> Created { get; } = Host.Members(
            $"P:{typeof(Lazy<>).FullName}.{nameof(Lazy<>.Value)}", $"P:{typeof(ThreadLocal<>).FullName}.{nameof(ThreadLocal<>.Value)}");

        internal ImmutableArray<ISymbol> Tests { get; } = Host.Members(
            $"P:{typeof(Lazy<>).FullName}.{nameof(Lazy<>.IsValueCreated)}", $"P:{typeof(ThreadLocal<>).FullName}.{nameof(ThreadLocal<>.IsValueCreated)}");

        internal ImmutableArray<ISymbol> Ensuring { get; } = Host.Members($"O:{typeof(LazyInitializer).FullName}.{nameof(LazyInitializer.EnsureInitialized)}");

        internal string? Release(IOperation read, ISymbol container)
            => container is IMethodSymbol { MethodKind: MethodKind.Destructor }
                or IMethodSymbol { Name: nameof(IDisposable.Dispose), Parameters: [{ Type.SpecialType: SpecialType.System_Boolean }] }
                || (container is IMethodSymbol method && OverridesOrImplements(method, held => IsOneOf(held, _runtime.Releases)))
                ? DisplayName(container)
                : Iterate(read.Parent, static held => held.Parent).OfType<IArgumentOperation>()
                    .FirstOrDefault(argument => argument is { Parameter: { Ordinal: 1, Type.TypeKind: TypeKind.Delegate }, Parent: IInvocationOperation call }
                        && IsOneOf(call.TargetMethod, _package.Uses))
                    ?.Parent is IInvocationOperation use
                    ? DisplayName(use.TargetMethod)
                    : null;
    }

    // --- [SERVICES]

    private sealed class Teardown(CompilationStart host, Releases releases) {
        private readonly Ownership _ownership = host.Table(static held => new Ownership(held));
        private readonly ConcurrentDictionary<IPropertySymbol, ImmutableArray<IFieldSymbol>> _storage = new(SymbolEqualityComparer.Default);
        private readonly ConcurrentQueue<(IPropertySymbol Property, Location Site, string Read, string Release, ImmutableArray<ISymbol> Tested)> _reads = new();

        internal void Read(OperationAnalysisContext analysis) {
            if (analysis.Operation is IPropertyReferenceOperation read && !IsWrite(read) && releases.Release(read, analysis.ContainingSymbol) is { } release)
                Released(read, release, analysis);
        }

        internal void Close(SymbolAnalysisContext end) {
            foreach (Diagnostic finding in
                from read in _reads
                from field in _storage.GetOrAdd(read.Property, property => [.. Stored(property, end)])
                where !read.Tested.Any(tested => IsSame(tested, field))
                select Diagnostic.Create(
                    Descriptors.TeardownConstruction, read.Site, read.Read, read.Release, field.IsImplicitlyDeclared ? Keep : $"release `{field.Name}` where it is set"))
                end.ReportDiagnostic(finding);
        }

        private void Released(IPropertyReferenceOperation read, string release, OperationAnalysisContext analysis) {
            if (IsOneOf(read.Property, releases.Created) && !Guarded(read, analysis, (condition, outcome) => outcome
                && SkipConversions(condition) is IPropertyReferenceOperation { Instance: { } tested, Property: var property } && IsOneOf(property, releases.Tests)
                && read.Instance is { } instance && IsSame(ReferencedSymbol(tested), ReferencedSymbol(instance))))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.TeardownConstruction, read.Syntax.GetLocation(), read.Syntax, release, Test));
            else if (IsInSource(read.Property))
                _reads.Enqueue((read.Property, read.Syntax.GetLocation(), read.Syntax.ToString(), release, Tested(read, analysis)));
        }

        private ImmutableArray<ISymbol> Tested(IOperation read, OperationAnalysisContext analysis)
            => [
                .. Root(read).DescendantsAndSelf().Select(static held => Ownership.Present(held, outcome: true) ?? Ownership.Present(held, outcome: false)).OfType<IFieldSymbol>()
                    .Distinct<ISymbol>(SymbolEqualityComparer.Default)
                    .Where(field => Guarded(read, analysis, (condition, outcome) => IsSame(Ownership.Present(condition, outcome), field))),
            ];

        private bool Guarded(IOperation read, OperationAnalysisContext analysis, Func<IOperation, bool, bool> proves)
            => host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken).Guarded(read, proves);

        private IEnumerable<IFieldSymbol> Stored(IPropertySymbol property, SymbolAnalysisContext end)
            => property.GetMethod is { } getter && Ownership.Block(_ownership.Body(getter, end.CancellationToken)) is { } block
                ? Kept(block.Operations is [IConditionalOperation { WhenFalse: null } test, IReturnOperation { ReturnedValue: not null }] ? test : SingleOperation(block))
                    .OfType<IFieldReferenceOperation>().Where(static target => target.Instance is null or IInstanceReferenceOperation).Select(static target => target.Field)
                : [];

        private IEnumerable<IOperation> Kept(IOperation? step)
            => step switch {
                ICoalesceAssignmentOperation { Target: var target } => [target],
                ICoalesceOperation { Value: var tested, WhenNull: var made } => Assigning(made, ReferencedSymbol(tested)),
                IConditionalOperation { Condition: var condition, WhenTrue: var made, WhenFalse: var otherwise }
                    => Assigning(made, Ownership.Present(condition, outcome: false)).Concat(Assigning(otherwise, Ownership.Present(condition, outcome: true))),
                IInvocationOperation call when IsOneOf(call.TargetMethod, releases.Ensuring) && Argument(call, 0) is { } target => [target],
                _ => [],
            };

        private static IEnumerable<IOperation> Assigning(IOperation? made, ISymbol? tested)
            => made?.DescendantsAndSelf().OfType<ISimpleAssignmentOperation>().Select(static assigned => assigned.Target).Where(target => IsSame(ReferencedSymbol(target), tested)) ?? [];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DisposablePropertyRule() : CompilationStartAnalyzer(Descriptors.DisposableProperty) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Ownership ownership = host.Table(static held => new Ownership(held));
        return [new AnalyzerAction.Operation([OperationKind.Return], (operation, analysis) => {
            if (operation is not IReturnOperation { ReturnedValue: { } value }
                || analysis.ContainingSymbol is not IMethodSymbol { MethodKind: MethodKind.PropertyGet, AssociatedSymbol: IPropertySymbol property }
                || IsInside<IAnonymousFunctionOperation>(value) || IsInside<ILocalFunctionOperation>(value)) return;

            DataFlow flow = host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            foreach (IOperation made in flow.ReachingDefinitions(value).Where(made => ownership.Makes(made, analysis.CancellationToken) && Transferred(made)
                && !flow.Copies(made).Any(copy => ownership.Stored(copy, analysis.CancellationToken))))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.DisposableProperty, made.Syntax.GetLocation(), DisplayName(property), made.Type?.ToDisplayString(s_displayFormat)));
        })];
    }

    private static bool Transferred(IOperation creation)
        => !Iterate(creation.Parent, static held => held.Parent).Any(static held => held is
            IAssignmentOperation { Target: IMemberReferenceOperation or IArrayElementReferenceOperation }
            or IVariableDeclaratorOperation { Symbol.IsUsing: true });
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnownedTemporaryRule() : CompilationStartAnalyzer(Descriptors.UnownedTemporary) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Ownership ownership = host.Table(static held => new Ownership(held));
        return [
            new AnalyzerAction.Operation([OperationKind.ObjectCreation, OperationKind.Invocation, OperationKind.PropertyReference], (found, analysis) => {
                if ((ownership.Allocates(found) || (ownership.Opens(found) && !ownership.Unowned(found.Type) && IsInside<IAnonymousFunctionOperation>(found)))
                    && TargetSymbol(found) is { } member && !IsCapturedAsSyntax(found, host) && !IsInside<INameOfOperation>(found) && ownership.Lost(found, analysis.CancellationToken))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.UnownedTemporary, found.Syntax.GetLocation(), DisplayName(member), found.Type?.ToDisplayString(s_displayFormat)));
            }),
            new AnalyzerAction.Operation([OperationKind.Argument], (found, analysis) => {
                if (found is not IArgumentOperation { Parameter.Type: var type, Parent: IInvocationOperation { TargetMethod: var member } } given) return;

                DataFlow Flowing() => host.Flow(given, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                if (ownership.Abandons(given, Flowing, analysis.CancellationToken))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.UnownedTemporary, given.Syntax.GetLocation(), DisplayName(member), type.ToDisplayString(s_displayFormat)));
                else if (ownership.Refused(given, Flowing, analysis.CancellationToken) is { } made && TargetSymbol(made) is { } maker)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.UnownedTemporary, made.Syntax.GetLocation(), DisplayName(maker), made.Type?.ToDisplayString(s_displayFormat)));
            }),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class FinalizerDisposeRule() : CompilationStartAnalyzer(Descriptors.FinalizerDispose) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Finalizers finalizers = host.Table(static held => new Finalizers(held));
        return [new AnalyzerAction.Operation([OperationKind.Invocation, OperationKind.MethodReference], (found, analysis) => {
            if (analysis.ContainingSymbol is not IMethodSymbol { Name: nameof(IDisposable.Dispose), Parameters: [{ Type.SpecialType: SpecialType.System_Boolean } disposing] } method
                || !Finalizers.Finalizing(method) || Iterate(found, static held => held.Parent).Any(held => Told(held, method, disposing))) return;

            bool Disposing(IOperation condition, bool outcome) => outcome && IsSame(Variable(SkipConversions(condition)), disposing);
            DataFlow flow = host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            if (TargetSymbol(found) is { } called && !flow.Guarded(found, Disposing)
                && finalizers.Managed(found, () => flow).Where(held => !flow.Guarded(held, Disposing)).Concat(finalizers.Helped(found, analysis.CancellationToken)).FirstOrDefault() is { } released)
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.FinalizerDispose, found.Syntax.GetLocation(), DisplayName(called), released.Member.Name, disposing.Name));
        })];
    }

    private static bool Told(IOperation held, IMethodSymbol method, IParameterSymbol disposing)
        => held is IInvocationOperation && held.Descendants().Any(read => IsSame(Variable(read), disposing)
            && !(ExplicitParent(read) is IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var ended } }
                && OverriddenMembersAndSelf(method).Any(overridden => IsSame(overridden, ended))));

    // --- [TABLES]

    private sealed class Finalizers(CompilationStart host) {
        private readonly Ownership _ownership = host.Table(static held => new Ownership(held));
        private readonly INamedTypeSymbol? _critical = host.Type("T:System.Runtime.ConstrainedExecution.CriticalFinalizerObject");

        internal static bool Finalizing(IMethodSymbol method)
            => OverriddenMembersAndSelf(method).Last().ContainingType is { } root && Finalized(method.ContainingType).Any(type => InheritsFrom(type, root));

        internal IEnumerable<IMemberReferenceOperation> Managed(IOperation found, Func<DataFlow> flow)
            => Released(found) is { Type: { IsReferenceType: true } type } receiver && Finalized(type).Any() && !BaseTypesAndSelf(type).Any(held => IsSame(held, _critical)) && flow() is var scope
                ? TraverseBreadthFirst([receiver], held => scope.ReachingDefinitions(held).SelectMany(origin => Sources(origin).Prepend(origin)))
                    .OfType<IMemberReferenceOperation>().Where(static held => held is {
                        Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Member: IFieldSymbol or IPropertySymbol,
                    })
                : [];

        internal IEnumerable<IMemberReferenceOperation> Helped(IOperation found, CancellationToken token)
            => from body in TraverseBreadthFirst<IMethodSymbol>(Helpers(found), helper => _ownership.Body(helper, token)?.Descendants().SelectMany(Helpers) ?? [], SymbolEqualityComparer.Default)
                   .Select(helper => _ownership.Body(helper, token)).OfType<IMethodBodyOperation>()
               let graph = ControlFlowGraph.Create(body, token)
               from step in body.Descendants()
               from held in Managed(step, () => host.Flow(step, graph, token))
               select held;

        private static IEnumerable<IMethodSymbol> Helpers(IOperation found)
            => found is IInvocationOperation { Instance: IInstanceReferenceOperation, TargetMethod: var helper } && IsNonVirtual(helper) ? [helper] : [];

        private static IEnumerable<ITypeSymbol> Finalized(ITypeSymbol type)
            => BaseTypesAndSelf(type).Where(static held => held.SpecialType is not SpecialType.System_Object && held.GetMembers(WellKnownMemberNames.DestructorName)
                .Any(static member => member is IMethodSymbol { MethodKind: MethodKind.Destructor } or IMethodSymbol { IsOverride: true, Parameters: [] }));

        private IOperation? Released(IOperation found)
            => found switch {
                IInvocationOperation call when _ownership.Releases(call.TargetMethod) => Receiver(call),
                IMethodReferenceOperation { Method: var method, Instance: var held } when _ownership.Releases(method) => held,
                _ => null,
            };

        private IEnumerable<IOperation> Sources(IOperation origin)
            => origin switch {
                IMemberReferenceOperation { Instance: { } owner and not IInstanceReferenceOperation } => [owner],
                IInvocationOperation call when Receiver(call) is { } source && _ownership.Holds(source.Type) => [source],
                IParameterReferenceOperation { Parameter.ContainingSymbol: var function }
                    when FirstAncestor<IAnonymousFunctionOperation>(origin, held => IsSame(held.Symbol, function)) is { } lambda
                        && FirstAncestor<IArgumentOperation>(lambda, static _ => true) is { Parent: IInvocationOperation taker } && Receiver(taker) is { } source
                        && _ownership.Holds(source.Type) => [source],
                _ => [],
            };
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnremovedHandlerRule() : CompilationStartAnalyzer(Descriptors.UnremovedHandler) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        ImmutableArray<ISymbol> ending = host.Members("T:Rhino.Display.DisplayConduit", "T:Rhino.UI.IPanel", "T:Grasshopper2.Doc.IDocumentObject");
        ImmutableArray<ISymbol> lasting = host.Members("T:Rhino.PlugIns.PlugIn", "T:Rhino.Commands.Command");
        ImmutableArray<ISymbol> weak = host.Members("E:System.Windows.Input.CommandManager.RequerySuggested");

        return [
            new AnalyzerAction.SymbolStart(scope => {
                if (scope.Symbol is not INamedTypeSymbol { IsStatic: false } owner || BaseTypesAndSelf(owner).Any(type => IsOneOf(type, lasting))
                    || !(runtime.Releasing(owner) || BaseTypesAndSelf(owner).Concat(owner.AllInterfaces).Any(type => IsOneOf(type, ending)))) return;

                Subscriptions held = new(host, owner, weak);
                scope.RegisterOperationAction(held.Read, OperationKind.EventAssignment);
                scope.RegisterSymbolEndAction(held.Close);
            }),
        ];
    }

    // --- [SERVICES]

    private sealed class Subscriptions(CompilationStart host, INamedTypeSymbol owner, ImmutableArray<ISymbol> weak) {
        private readonly ConcurrentBag<(IEventSymbol Event, Location Site, ImmutableArray<ISymbol> Delegates)> _added = [];
        private readonly ConcurrentBag<(IEventSymbol Event, ISymbol Delegate)> _removed = [];
        private readonly ConcurrentBag<(IFieldSymbol Field, ISymbol Delegate)> _retained = [];

        internal void Read(OperationAnalysisContext analysis) {
            if (analysis.Operation is not IEventAssignmentOperation assignment || Subscribed(assignment) is not { } subscribed || IsOneOf(subscribed, weak)
                || !IsSame(analysis.ContainingSymbol.ContainingType, owner)) return;

            DataFlow flow = host.Flow(assignment, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            ImmutableArray<ISymbol?> callbacks = Callbacks(assignment, flow);
            if (callbacks.IsEmpty || callbacks.Any(static callback => callback is null)) return;

            if (assignment.Adds) {
                foreach (IFieldSymbol field in flow.ReachingDefinitions(assignment.HandlerValue).Select(Handler).OfType<IFieldSymbol>())
                    if (Stored(field, Root(assignment), flow) is [{ } last] && !IsSame(last, field)) _retained.Add((field, last));
                _added.Add((subscribed, assignment.Syntax.GetLocation(), [.. callbacks.OfType<ISymbol>()]));
            } else if (callbacks is [{ } callback] && !Renewed(assignment, subscribed, callback, flow))
                _removed.Add((subscribed, callback));
        }

        internal void Close(SymbolAnalysisContext end) {
            ILookup<ISymbol, ISymbol> saved = _retained.ToLookup(static ISymbol (row) => row.Field, static row => row.Delegate, SymbolEqualityComparer.Default);
            ILookup<ISymbol, ISymbol> detached = (
                from row in _removed
                from callback in saved[row.Delegate].Prepend(row.Delegate)
                select (row.Event, callback)).ToLookup(static ISymbol (row) => row.Event, static row => row.callback, SymbolEqualityComparer.Default);
            foreach ((IEventSymbol subscribed, Location site, ImmutableArray<ISymbol> callbacks) in _added)
                if (callbacks.Any(callback => !detached[subscribed].Contains(callback, SymbolEqualityComparer.Default)))
                    end.ReportDiagnostic(Diagnostic.Create(Descriptors.UnremovedHandler, site, DisplayName(subscribed), owner.Name));
        }

        private static IEventSymbol? Subscribed(IEventAssignmentOperation assignment)
            => assignment.EventReference is IEventReferenceOperation { Event: { IsStatic: true } subscribed } ? subscribed : null;

        private static bool Renewed(IEventAssignmentOperation removal, IEventSymbol subscribed, ISymbol callback, DataFlow flow)
            => Root(removal).DescendantsAndSelf().OfType<IEventAssignmentOperation>()
                .Where(held => held.Adds && IsSame(Subscribed(held), subscribed) && ContainingBody(held) == ContainingBody(removal) && Callbacks(held, flow) is [{ } added] && IsSame(added, callback))
                .ToImmutableArray<IOperation>() is { IsEmpty: false } renewals && !flow.Exits(removal, renewals.Contains);

        private static ImmutableArray<ISymbol?> Callbacks(IEventAssignmentOperation assignment, DataFlow flow)
            => [
                .. flow.ReachingDefinitions(assignment.HandlerValue)
                    .SelectMany(origin => Handler(origin) is IFieldSymbol field ? Stored(field, origin, flow) : [Handler(origin)]),
            ];

        private static ImmutableArray<ISymbol?> Stored(IFieldSymbol field, IOperation site, DataFlow flow)
            => flow.Before(site, held => held is ISimpleAssignmentOperation write && IsSame(Handler(write.Target), field)) switch {
                ( { IsEmpty: false } writes, false) => [.. writes.OfType<ISimpleAssignmentOperation>()
                    .SelectMany(write => flow.ReachingDefinitions(write.Value)).Select(Handler).Distinct(SymbolEqualityComparer.Default)],
                _ => [field],
            };

        private static ISymbol? Handler(IOperation origin)
            => origin switch {
                IMethodReferenceOperation {
                    Method.IsStatic: false, Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
                } method
                    => method.Method,
                IFieldReferenceOperation {
                    Field.IsStatic: false, Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
                } field
                    => field.Field,
                IAnonymousFunctionOperation { Symbol.IsStatic: false } lambda
                    when lambda.Body.Descendants().Any(static held => held is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance })
                    => lambda.Symbol,
                _ => null,
            };
    }
}
