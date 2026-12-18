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
            var result => result as IInvocationOperation,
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
            && ((test as IMemberReferenceOperation)?.Instance ?? (test as IInvocationOperation)?.Instance) is { Type.IsValueType: true } subject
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
                    && IsCopy(SkipConversions(instance), IsInside<IAnonymousFunctionOperation>(call) || IsInside<ILocalFunctionOperation>(call) ? null : analysis.ContainingSymbol as IMethodSymbol)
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
        private readonly ImmutableArray<ISymbol> _declaredEdits = host.Members(MemberRole.ReceiverEdit);
        private readonly INamedTypeSymbol? _span = host.Type(typeof(Span<>));
        private readonly ConcurrentDictionary<IMethodSymbol, bool> _isEdit = new(SymbolEqualityComparer.Default);

        internal bool IsEdit(IMethodSymbol method, CancellationToken token)
            => _isEdit.GetOrAdd(method, candidate => !HasPointer(candidate.ContainingType)
                && TraverseBreadthFirst<IMethodSymbol>([candidate], caller => Receivers(caller, token).Select(static receiver
                    => receiver is { Type.IsValueType: true, Parent: IInvocationOperation { TargetMethod: { IsReadOnly: false } target, Instance: var instance } } && instance == receiver
                        ? target.OriginalDefinition : null).OfType<IMethodSymbol>(), SymbolEqualityComparer.Default)
                .Any(target => IsOneOf(target, _declaredEdits) || IsEditBySignature(target)
                    || Receivers(target, token).Any(static receiver => IsWrite(receiver) && receiver is not IPropertyReferenceOperation { Property.SetMethod.IsReadOnly: true })));

        private bool IsEditBySignature(IMethodSymbol method)
            => method is {
                DeclaringSyntaxReferences.IsEmpty: true, MethodKind: MethodKind.Ordinary, IsOverride: false, ReturnType.SpecialType: SpecialType.System_Void or SpecialType.System_Boolean,
                ContainingType: { IsUnmanagedType: true, IsReadOnly: false },
            } && !ImplementsInterfaceMember(method)
            && method.Parameters.All(parameter => parameter is { RefKind: RefKind.None or RefKind.In or RefKind.RefReadOnlyParameter, Type: var type }
                && !IsSame(type, _span) && type switch { { SpecialType: SpecialType.System_String } or ITypeParameterSymbol => true,
                    { TypeKind: TypeKind.Interface } => !type.AllInterfaces.Prepend(type).SelectMany(static contract => contract.GetMembers())
                        .Any(static member => member is IMethodSymbol { ReturnsVoid: true }),
                    _ => type is { IsReferenceType: false, TypeKind: not (TypeKind.Pointer or TypeKind.FunctionPointer) },
                });

        private IEnumerable<IOperation> Receivers(IMethodSymbol method, CancellationToken token)
            => from declaration in method.DeclaringSyntaxReferences
               from operation in host.Operation(declaration.GetSyntax(token), token)?.DescendantsAndSelf() ?? []
               where operation is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
               from receiver in Iterate(
                   operation, static value => value is { Type.IsValueType: true, Parent: IMemberReferenceOperation member } && member.Instance == value ? member : null)
               select receiver;

        private static bool HasPointer(ITypeSymbol type)
            => TraverseBreadthFirst<ITypeSymbol>([type], static part => part is { TypeKind: TypeKind.Struct, SpecialType: SpecialType.None }
                    ? part.GetMembers().OfType<IFieldSymbol>().Where(static field => !field.IsStatic).Select(static field => field.Type)
                    : [], SymbolEqualityComparer.Default)
                .Any(static part => part is IPointerTypeSymbol or IFunctionPointerTypeSymbol or { SpecialType: SpecialType.System_IntPtr or SpecialType.System_UIntPtr });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UntestedResultRule() : UntestedResultAnalyzer(Descriptors.UntestedResult) {
    internal override IEnumerable<ResultFamily> Families(CompilationStart host)
        => [
            new(
                host.Members(
                    "P:AppKit.NSScreen.MainScreen", "O:AppKit.NSColor.UsingColorSpace",
                    "P:Metal.IMTLCommandBuffer.BlitCommandEncoder", "P:Metal.IMTLCommandBuffer.ComputeCommandEncoder", "O:Metal.IMTLCommandBuffer.CreateRenderCommandEncoder",
                    "O:Metal.IMTLCommandBuffer.CreateComputeCommandEncoder", "O:Metal.IMTLCommandBuffer.CreateBlitCommandEncoder",
                    "O:Metal.IMTLCommandBuffer.CreateResourceStateCommandEncoder", "O:Metal.IMTLCommandBuffer.CreateAccelerationStructureCommandEncoder",
                    "M:Metal.IMTLDevice.CreateFence",
                    "O:SkiaSharp.SKSurface.Create", "O:SkiaSharp.SKSurface.Snapshot", "O:SkiaSharp.SKImage.FromPixelCopy", "O:SkiaSharp.SKTypeface.OpenStream"),
                [null], host.Members("O:SkiaSharp.HarfBuzz.BlobExtensions.ToHarfBuzzBlob")),
            new(
                host.Members(
                    "O:System.String.IndexOf", "O:System.String.IndexOfAny", "O:System.String.LastIndexOf", "O:System.String.LastIndexOfAny",
                    "O:System.Array.IndexOf", "O:System.Array.LastIndexOf", "O:System.Array.FindIndex", "O:System.Array.FindLastIndex", "O:System.Array.BinarySearch",
                    "O:System.Collections.Generic.List`1.IndexOf", "O:System.Collections.Generic.List`1.LastIndexOf", "O:System.Collections.Generic.List`1.FindIndex",
                    "O:System.Collections.Generic.List`1.FindLastIndex", "O:System.Collections.Generic.List`1.BinarySearch",
                    "O:System.MemoryExtensions.IndexOf", "O:System.MemoryExtensions.IndexOfAny", "O:System.MemoryExtensions.IndexOfAnyExcept",
                    "O:System.MemoryExtensions.LastIndexOf", "O:System.MemoryExtensions.LastIndexOfAny", "O:System.MemoryExtensions.BinarySearch"),
                [-1d], []),
            new(
                host.Members("P:System.Globalization.CultureInfo.LCID"), [4096d],
                host.Members(
                    "M:System.Globalization.CultureInfo.#ctor(System.Int32)", "M:System.Globalization.CultureInfo.#ctor(System.Int32,System.Boolean)",
                    "M:System.Globalization.CultureInfo.GetCultureInfo(System.Int32)")),
        ];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class AllocatedTypeCastRule() : CompilationStartAnalyzer(Descriptors.AllocatedTypeCast) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.MemberReference(host.Members("M:Foundation.NSObject.Alloc(ObjCRuntime.Class)"), (operation, analysis)
                => operation is IInvocationOperation { TargetMethod: { ReturnType: INamedTypeSymbol allocated } method }
                    ? from value in host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken).Copies(operation)
                      where value == operation || Variable(value) is not null
                      from target in TestedTypes(value)
                      where InheritsFrom(target, allocated) && !IsSame(target, allocated)
                      select Diagnostic.Create(Descriptors.AllocatedTypeCast, ExplicitParent(value)!.Syntax.GetLocation(), DisplayName(method), allocated.Name, target.Name)
                    : []),
        ];

    private static IEnumerable<ITypeSymbol> TestedTypes(IOperation value)
        => (ExplicitParent(value) switch {
            IConversionOperation { OperatorMethod: null, Type: { } target } => [target],
            IIsTypeOperation { TypeOperand: var target } => [target],
            IIsPatternOperation { Pattern: var pattern } => MatchedTypes(pattern),
            { } choice when SwitchArms(choice) is (var subject, var arms) && SkipConversions(subject) == value
                => arms.Select(static arm => arm.Test).OfType<IPatternOperation>().SelectMany(MatchedTypes),
            _ => [],
        }).OfType<ITypeSymbol>();

    private static IEnumerable<ITypeSymbol?> MatchedTypes(IPatternOperation pattern)
        => pattern switch {
            INegatedPatternOperation { Pattern: var inner } => MatchedTypes(inner),
            IBinaryPatternOperation { LeftPattern: var left, RightPattern: var right } => MatchedTypes(left).Concat(MatchedTypes(right)),
            IDeclarationPatternOperation { MatchedType: var target } => [target],
            IRecursivePatternOperation { MatchedType: var target } => [target],
            ITypePatternOperation { MatchedType: var target } => [target],
            _ => [],
        };
}
