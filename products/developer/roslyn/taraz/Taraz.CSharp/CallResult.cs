using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Thinktecture;

namespace Taraz.CSharp;

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class DroppedCalls {
    internal static readonly ImmutableArray<OperationKind> s_kinds = [OperationKind.ExpressionStatement, OperationKind.SimpleAssignment];

    internal static IInvocationOperation? DroppedCall(IOperation operation)
        => LastCall(operation switch {
            IExpressionStatementOperation { Operation: var value } => value,
            ISimpleAssignmentOperation { Target: IDiscardOperation, Value: var value } => value,
            ISimpleAssignmentOperation { Target: IParameterReferenceOperation { Parameter: var parameter }, Value: var value }
                when parameter.IsDiscard || (string.Equals(parameter.Name, "_", StringComparison.Ordinal) && References(operation, parameter).All(IsWrite)) => value,
            _ => null,
        });

    private static IInvocationOperation? LastCall(IOperation? value)
        => value is null ? null : SkipConversions(value) switch {
            IConditionalAccessOperation { WhenNotNull: var access } => LastCall(access),
            IInvocationOperation call => call,
            _ => null,
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DroppedOutcomeRule() : CompilationStartAnalyzer(Descriptors.DroppedOutcome) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ThinktectureSymbols generated = host.Table(static start => new ThinktectureSymbols(start));
        TestSymbols tests = host.Table(static start => new TestSymbols(start));
        ImmutableArray<ISymbol> filled = host.Members(MemberRole.FilledOutput);
        return [
            new AnalyzerAction.Operation(DroppedCalls.s_kinds, (operation, analysis)
                => DroppedCalls.DroppedCall(operation) is { TargetMethod: var method } call
                    && (method.ReturnType.SpecialType is SpecialType.System_Boolean
                        || method.ReturnType.AllInterfaces.Any(contract => IsSame(contract, generated.ValidationError)))
                    && call.Arguments.Any(static argument => argument.Parameter?.RefKind is RefKind.Out)
                    && !OverridesOrImplements(method, member => IsOneOf(member, filled))
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && call.Arguments.Where(static argument => argument.Parameter?.RefKind is RefKind.Out
                        && argument.Value is IDeclarationExpressionOperation { Expression: ILocalReferenceOperation } or ILocalReferenceOperation)
                        .SelectMany(argument => flow.Reads(argument)).Any(read => !IsTested(read, tests, flow))
                        ? [Diagnostic.Create(Descriptors.DroppedOutcome, call.Syntax.GetLocation(), method.Name)]
                        : []),
        ];
    }

    private static bool IsTested(IOperation read, TestSymbols tests, DataFlow flow) {
        AssumedValue missing = new(flow, tests, AssumedValue.Default(read.Type), value => IsSame(Variable(SkipConversions(value)), Variable(read)));
        bool ReadsMember(IOperation? condition)
            => (condition is null ? null : SkipConversions(condition)) is { Type.SpecialType: SpecialType.System_Boolean } test
            && CallGraph.Instance(test) is { Type.IsValueType: true } subject
            && IsSame(Variable(SkipConversions(subject)), Variable(read));
        return ExplicitParent(read) switch {
            IConditionalAccessOperation { Operation: var subject } => SkipConversions(subject) == read,
            ICoalesceOperation { Value: var subject } => SkipConversions(subject) == read,
            ICoalesceAssignmentOperation { Target: var subject } => subject == read,
            ISwitchExpressionOperation { Value: var subject } => SkipConversions(subject) == read,
            ISwitchOperation { Value: var subject } => SkipConversions(subject) == read,
            var test => read.Type?.SpecialType is not SpecialType.System_Boolean
                && (ReadsMember(test) || missing.Truth(test is IArgumentOperation { Parent: var call } ? call : test) is not null),
        } || flow.Guarded(read, (condition, outcome) => missing.Refutes(condition, outcome) || ReadsMember(condition));
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DroppedStructEditRule() : CompilationStartAnalyzer(Descriptors.DroppedStructEdit) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RuntimeSymbols runtime = host.Table(static start => new RuntimeSymbols(start));
        ReceiverEdits edits = host.Table(static start => new ReceiverEdits(start));
        return [
            new AnalyzerAction.Operation(DroppedCalls.s_kinds, (operation, analysis)
                => DroppedCalls.DroppedCall(operation) is {
                    TargetMethod: { IsStatic: false, IsReadOnly: false, ContainingType: { TypeKind: TypeKind.Struct, IsReadOnly: false } } method,
                    Instance: { } instance,
                } call
                    && !call.Arguments.Any(static argument => argument.Parameter?.RefKind is RefKind.Out)
                    && IsCopy(SkipConversions(instance), CallGraph.EnclosingFunction(call) is null && analysis.ContainingSymbol is IMethodSymbol writer ? writer : null)
                    && !runtime.IsDispose(method) && edits.IsEdit(method.OriginalDefinition, analysis.CancellationToken)
                        ? [Diagnostic.Create(Descriptors.DroppedStructEdit, call.Syntax.GetLocation(), method.Name, instance.Syntax)]
                        : []),
        ];
    }

    private static bool IsCopy(IOperation instance, IMethodSymbol? writer)
        => instance switch {
            IPropertyReferenceOperation { Property.ReturnsByRef: false } => true,
            IInvocationOperation { TargetMethod.ReturnsByRef: false } => true,
            IObjectCreationOperation or IDefaultValueOperation => true,
            IConversionOperation { Operand.Type.IsReferenceType: true } => true,
            IFieldReferenceOperation { Field: { IsReadOnly: true } field, Instance: var owner }
                => !(IsSame(writer?.ContainingType, field.ContainingType) && (field.IsStatic
                    ? writer is { MethodKind: MethodKind.StaticConstructor }
                    : writer is { MethodKind: MethodKind.Constructor } or { IsInitOnly: true } && owner is IInstanceReferenceOperation)),
            IFieldReferenceOperation { Instance: { Type.IsValueType: true } owner } => IsCopy(SkipConversions(owner), writer),
            IParameterReferenceOperation { Parameter.RefKind: RefKind.In or RefKind.RefReadOnlyParameter } => true,
            ILocalReferenceOperation { Local: { IsForEach: true, RefKind: RefKind.None } or { RefKind: RefKind.RefReadOnly } } => true,
            _ => false,
        };

    // --- [TABLES]

    private sealed class ReceiverEdits(CompilationStart host) {
        private readonly ImmutableHashSet<ISymbol> _declaredEdits = [
            with(DeclarationComparer.s_shared),
            .. host.Members(MemberRole.ReceiverEdit),
            .. host.Members(
                "O:System.Drawing.Point.Offset", "O:System.Drawing.Rectangle.Offset", "O:System.Drawing.RectangleF.Offset",
                "O:System.Drawing.Rectangle.Inflate", "O:System.Drawing.RectangleF.Inflate", "O:System.Drawing.Rectangle.Intersect", "O:System.Drawing.RectangleF.Intersect",
                "O:System.HashCode.Add", "O:System.HashCode.AddBytes", "O:System.Threading.SpinWait.Reset", "O:System.Threading.SpinWait.SpinOnce"),
        ];
        private readonly ConcurrentDictionary<IMethodSymbol, (bool Writes, ImmutableArray<IMethodSymbol> Calls)> _effects = new(SymbolEqualityComparer.Default);

        internal bool IsEdit(IMethodSymbol method, CancellationToken token)
            => !HasPointer(method.ContainingType) && TraverseBreadthFirst<IMethodSymbol>([method], caller => Effects(caller, token).Calls, SymbolEqualityComparer.Default)
                .Any(target => Effects(target, token).Writes);

        private (bool Writes, ImmutableArray<IMethodSymbol> Calls) Effects(IMethodSymbol method, CancellationToken token)
            => _effects.GetOrAdd(method, candidate => _declaredEdits.Contains(candidate) ? (true, [])
                : host.Declaration(candidate, token) is { } body && body.Descendants(static part => part is not (IAnonymousFunctionOperation or ILocalFunctionOperation or INameOfOperation))
                    .Where(static part => part is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance })
                    .SelectMany(static instance => Iterate(instance, static value => value switch {
                        IPropertyReferenceOperation { Property.ReturnsByRef: false } or IFieldReferenceOperation { Field.IsReadOnly: true } => null,
                        { Type.IsValueType: true, Parent: IMemberReferenceOperation member } when member.Instance == value => member,
                        _ => null,
                    })).ToImmutableArray() is var receivers
                    ? (receivers.Any(static receiver => IsWrite(receiver) && receiver is not IPropertyReferenceOperation { Property.SetMethod.IsReadOnly: true }), [
                        .. receivers.Select(static receiver => receiver is { Type.IsValueType: true, Parent: IInvocationOperation { TargetMethod: { IsReadOnly: false } invoked } call }
                            and not (IPropertyReferenceOperation { Property.ReturnsByRef: false } or IFieldReferenceOperation { Field.IsReadOnly: true })
                            && call.Instance == receiver ? invoked.OriginalDefinition : null).OfType<IMethodSymbol>(),
                    ])
                    : (false, []));

        private static bool HasPointer(ITypeSymbol type)
            => TraverseBreadthFirst<ITypeSymbol>([type], static part => part is { TypeKind: TypeKind.Struct, SpecialType: SpecialType.None }
                    ? part.GetMembers().OfType<IFieldSymbol>().Where(static field => !field.IsStatic).Select(static field => field.Type)
                    : [], SymbolEqualityComparer.Default)
                .Any(static part => part is IPointerTypeSymbol or IFunctionPointerTypeSymbol or { SpecialType: SpecialType.System_IntPtr or SpecialType.System_UIntPtr });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UntestedResultRule() : UntestedResultAnalyzer(Descriptors.UntestedResult) {
    internal static ImmutableArray<ISymbol> NullableMembers(CompilationStart host) => host.Members(
        "P:AppKit.NSScreen.MainScreen", "O:AppKit.NSColor.UsingColorSpace",
        "P:Metal.IMTLCommandBuffer.BlitCommandEncoder", "P:Metal.IMTLCommandBuffer.ComputeCommandEncoder", "O:Metal.IMTLCommandBuffer.CreateRenderCommandEncoder",
        "O:Metal.IMTLCommandBuffer.CreateComputeCommandEncoder", "O:Metal.IMTLCommandBuffer.CreateBlitCommandEncoder",
        "O:Metal.IMTLCommandBuffer.CreateResourceStateCommandEncoder", "O:Metal.IMTLCommandBuffer.CreateAccelerationStructureCommandEncoder",
        "M:Metal.IMTLDevice.CreateFence",
        "O:SkiaSharp.SKSurface.Create", "O:SkiaSharp.SKSurface.Snapshot", "O:SkiaSharp.SKImage.FromPixelCopy", "O:SkiaSharp.SKTypeface.OpenStream");

    internal override IEnumerable<ResultFamily> Families(CompilationStart host)
        => [
            new(NullableMembers(host), [null], host.Members("O:SkiaSharp.HarfBuzz.BlobExtensions.ToHarfBuzzBlob")),
            new(
                host.Members(
                    "O:System.String.IndexOf", "O:System.String.IndexOfAny", "O:System.String.LastIndexOf", "O:System.String.LastIndexOfAny",
                    "O:System.Array.IndexOf", "O:System.Array.LastIndexOf", "O:System.Array.FindIndex", "O:System.Array.FindLastIndex", "O:System.Array.BinarySearch",
                    "O:System.Collections.Generic.List`1.IndexOf", "O:System.Collections.Generic.List`1.LastIndexOf", "O:System.Collections.Generic.List`1.FindIndex",
                    "O:System.Collections.Generic.List`1.FindLastIndex", "O:System.Collections.Generic.List`1.BinarySearch",
                    "O:System.MemoryExtensions.IndexOf", "O:System.MemoryExtensions.IndexOfAny", "O:System.MemoryExtensions.IndexOfAnyExcept",
                    "O:System.MemoryExtensions.LastIndexOf", "O:System.MemoryExtensions.LastIndexOfAny", "O:System.MemoryExtensions.BinarySearch"),
                [-1d], [], Guards: host.Members(
                    "O:System.String.Contains", "O:System.Collections.Generic.List`1.Contains", "O:System.MemoryExtensions.Contains",
                    "O:System.Array.Exists", "O:System.Collections.Generic.List`1.Exists")),
            new(
                host.Members("P:System.Globalization.CultureInfo.LCID"), [4096d],
                host.Members(
                    "M:System.Globalization.CultureInfo.#ctor(System.Int32)", "M:System.Globalization.CultureInfo.#ctor(System.Int32,System.Boolean)",
                    "M:System.Globalization.CultureInfo.GetCultureInfo(System.Int32)")),
        ];
}
