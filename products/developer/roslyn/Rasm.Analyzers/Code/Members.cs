using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Rasm.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TrySiblingAnalyzer() : RasmAnalyzer(Descriptors.TrySibling) {
    protected override void Start(CompilationStartAnalysisContext start) {
        static IMethodSymbol? Sibling(IMethodSymbol method, string name) =>
            method.ContainingType.GetMembers(name).OfType<IMethodSymbol>().Where(tried => tried.Arity == method.Arity && tried.IsStatic == method.IsStatic)
                .Select(tried => tried.IsGenericMethod ? tried.Construct([.. method.TypeArguments]) : tried)
                .FirstOrDefault(tried => tried is { ReturnType.SpecialType: SpecialType.System_Boolean } && tried.Parameters.Length == method.Parameters.Length + 1
                    && tried.Parameters[method.Parameters.Length] is { RefKind: RefKind.Out } result && SymbolEqualityComparer.Default.Equals(result.Type, method.ReturnType)
                    && method.Parameters.Zip(tried.Parameters, static (held, other) => other.RefKind is RefKind.None && SymbolEqualityComparer.Default.Equals(held.Type, other.Type)).All(static same => same));
        Report<IOperation>(start, [OperationKind.Invocation, OperationKind.PropertyReference], (operation, analysis) =>
            (operation switch {
                IInvocationOperation { TargetMethod: { ReturnsVoid: false, MethodKind: MethodKind.Ordinary } method } => Sibling(method.ReducedFrom ?? method, $"Try{method.Name}"),
                IPropertyReferenceOperation { Property: { IsIndexer: true, GetMethod: { } getter } } read when !Written(read) => Sibling(getter, "TryGetValue"),
                _ => null,
            }) is { } sibling && !Same(Enclosing(analysis.ContainingSymbol), sibling)
                ? [Diagnostic.Create(Descriptors.TrySibling, operation.Syntax.GetLocation(), operation.Syntax, sibling.Name)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EncodedHandoffAnalyzer() : RasmAnalyzer(Descriptors.EncodedHandoff) {
    private static readonly ImmutableArray<(string Type, string Member)> s_encoders = [
        ("SkiaSharp.SKImage", "Encode"), ("SkiaSharp.SKBitmap", "Encode"), ("SkiaSharp.SKPixmap", "Encode"),
        ("Eto.Drawing.Bitmap", "ToByteArray"), ("Eto.Drawing.Bitmap", "Save"), ("System.Drawing.Image", "Save"),
    ];

    private static readonly ImmutableArray<(string Type, string Member)> s_decoders = [
        ("SkiaSharp.SKImage", "FromEncodedData"), ("SkiaSharp.SKBitmap", "Decode"), ("SkiaSharp.SKCodec", "Create"), ("System.Drawing.Image", "FromStream"),
        ("Eto.Drawing.Bitmap", WellKnownMemberNames.InstanceConstructorName), ("Eto.Drawing.Icon", WellKnownMemberNames.InstanceConstructorName),
        ("System.Drawing.Bitmap", WellKnownMemberNames.InstanceConstructorName),
    ];

    protected override void Start(CompilationStartAnalysisContext start) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(start.Compilation);
        INamedTypeSymbol? stream = types.GetOrCreateTypeByMetadataName("System.IO.Stream");
        ImmutableArray<IMethodSymbol> encoders = [.. s_encoders.SelectMany(row => Members(types.GetOrCreateTypeByMetadataName(row.Type), row.Member))];
        ImmutableArray<IMethodSymbol> decoders = [.. s_decoders.SelectMany(row => Members(types.GetOrCreateTypeByMetadataName(row.Type), row.Member))
            .Where(method => method.MethodKind is not MethodKind.Constructor
                || method.Parameters.Any(parameter => Same(parameter.Type, stream) || parameter.Type is IArrayTypeSymbol { ElementType.SpecialType: SpecialType.System_Byte }))];
        if (encoders.IsEmpty || decoders.IsEmpty) return;
        ControlFlow flow = ControlFlow.For(start.Compilation);
        Report<IOperation>(start, [OperationKind.Invocation, OperationKind.ObjectCreation], (operation, analysis) =>
            Target(operation) is IMethodSymbol decoder && Among(decoder, decoders) && Encoded(operation, encoders, flow, analysis.CancellationToken) is { } encoder
                ? [Diagnostic.Create(Descriptors.EncodedHandoff, operation.Syntax.GetLocation(), Label(decoder), Label(encoder.TargetMethod))]
                : []);
        static IInvocationOperation? Encoded(IOperation decode, ImmutableArray<IMethodSymbol> encoders, ControlFlow flow, CancellationToken token) {
            HashSet<ISymbol> carriers = [with(SymbolEqualityComparer.Default)];
            return ControlFlow.Trace(decode.ChildOperations.OfType<IArgumentOperation>().Select(static argument => ControlFlow.At(argument.Value)), current => {
                ImmutableArray<IOperation> parts = [.. current.Operation.DescendantsAndSelf()];
                ImmutableArray<IOperation> references = [.. parts.Where(static part => part is ILocalReferenceOperation or IFlowCaptureReferenceOperation)];
                carriers.UnionWith(references.Select(Variable).OfType<ISymbol>());
                return (references.SelectMany(part => flow.Values(current.With(part), token)).Where(static definition => definition.HasValue).Select(static definition => definition.Value),
                    parts.OfType<IInvocationOperation>().Where(call => Among(call.TargetMethod, encoders)));
            }, depthFirst: true, token).FirstOrDefault()
                ?? Root(decode).DescendantsAndSelf().OfType<IInvocationOperation>()
                    .FirstOrDefault(call => Among(call.TargetMethod, encoders) && call.Arguments.Any(argument => Variable(Stripped(argument.Value)) is { } held && carriers.Contains(held)));
        }
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StoredCollectionViewAnalyzer() : RasmAnalyzer(Descriptors.StoredCollectionView) {
    private static readonly ImmutableArray<string> s_copies = ["ToArray", "AsMemory", "AsSpan", "ToImmutableArray", "ToList", "ToSeq", "ToArr", "ToLst", "Strict"];

    protected override void Start(CompilationStartAnalysisContext start) {
        ImmutableArray<INamedTypeSymbol> memories = [.. new[] { "System.Memory`1", "System.ReadOnlyMemory`1" }.Select(start.Compilation.GetTypeByMetadataName).OfType<INamedTypeSymbol>()];
        static ISymbol? Held(IOperation value, INamedTypeSymbol owner) =>
            Stripped(value) switch {
                IMemberReferenceOperation { Member: IFieldSymbol or IPropertySymbol, Member.IsStatic: false, Instance: null or IInstanceReferenceOperation } reference when Same(reference.Member.ContainingType, owner) => reference.Member,
                IParameterReferenceOperation { Parameter: { ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Constructor } constructor } parameter }
                    when Same(constructor.ContainingType, owner) && constructor.DeclaringSyntaxReferences.Any(static held => held.GetSyntax() is TypeDeclarationSyntax) => parameter,
                _ => null,
            };
        ISymbol? Copied(IOperation value, INamedTypeSymbol owner) =>
            Stripped(value) switch {
                IInvocationOperation call when s_copies.Contains(call.TargetMethod.Name) && Receiver(call) is { } receiver => Held(receiver, owner) ?? Copied(receiver, owner),
                ICollectionExpressionOperation { Elements: [ISpreadOperation { Operand: var spread }] } => Held(spread, owner),
                IObjectCreationOperation { Type: { } created, Arguments: [var first, ..] } when Among(created.OriginalDefinition, memories) => Held(first.Value, owner) ?? Copied(first.Value, owner),
                _ => null,
            };
        Report<IOperation>(start, [OperationKind.FieldInitializer, OperationKind.PropertyInitializer, OperationKind.SimpleAssignment], (operation, analysis) =>
            (operation switch {
                IFieldInitializerOperation { InitializedFields: [{ IsStatic: false, IsConst: false, ContainingType: var owner } field], Value: var value } => (Stored: (ISymbol?)field, Held: Copied(value, owner)),
                IPropertyInitializerOperation { InitializedProperties: [{ IsStatic: false, ContainingType: var owner } property], Value: var value } => (Stored: property, Held: Copied(value, owner)),
                ISimpleAssignmentOperation { Target: var target, Value: var value } when analysis.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var owner }
                    && Held(target, owner) is IFieldSymbol or IPropertySymbol => (Stored: Held(target, owner), Held: Copied(value, owner)),
                _ => (Stored: null, Held: null),
            }) is ({ } stored, { } held)
                ? [Diagnostic.Create(Descriptors.StoredCollectionView, operation.Syntax.GetLocation(), stored.Name, held.Name)]
                : []);
    }
}
