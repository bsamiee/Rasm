using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TrySiblingAnalyzer() : RuleAnalyzer(Descriptors.TrySibling) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        static IMethodSymbol? Sibling(IMethodSymbol method, string name) => (
            from candidate in method.ContainingType.GetMembers(name).OfType<IMethodSymbol>()
            where candidate.Arity == method.Arity && candidate.IsStatic == method.IsStatic && candidate.Parameters.Length == method.Parameters.Length + 1
            let tried = candidate.IsGenericMethod ? candidate.Construct([.. method.TypeArguments]) : candidate
            where tried is { ReturnType.SpecialType: SpecialType.System_Boolean, Parameters: [.., { RefKind: RefKind.Out, Type: var result }] }
                && SymbolEqualityComparer.Default.Equals(result, method.ReturnType)
                && method.Parameters.Zip(tried.Parameters, static (held, other) => other.RefKind is RefKind.None && SymbolEqualityComparer.Default.Equals(held.Type, other.Type)).All(static same => same)
            select tried).FirstOrDefault();
        return [new Rule.Operations<IOperation>([OperationKind.Invocation, OperationKind.PropertyReference], static (operation, analysis) =>
            (operation switch {
                IInvocationOperation { TargetMethod: { ReturnsVoid: false, MethodKind: MethodKind.Ordinary } method } => Sibling(method.ReducedFrom ?? method, $"Try{method.Name}"),
                IPropertyReferenceOperation { Property: { IsIndexer: true, GetMethod: { } getter } } read when !Written(read) => Sibling(getter, "TryGetValue"),
                _ => null,
            }) is { } sibling && !Same(Enclosing(analysis.ContainingSymbol), sibling)
                ? [Diagnostic.Create(Descriptors.TrySibling, operation.Syntax.GetLocation(), operation.Syntax, sibling.Name)]
                : [])];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EncodedHandoffAnalyzer() : RuleAnalyzer(Descriptors.EncodedHandoff) {
    private static readonly ImmutableArray<(string Type, string Member)> s_encoders = [
        ("SkiaSharp.SKImage", "Encode"), ("SkiaSharp.SKBitmap", "Encode"), ("SkiaSharp.SKPixmap", "Encode"),
        ("Eto.Drawing.Bitmap", "ToByteArray"), ("Eto.Drawing.Bitmap", "Save"), ("System.Drawing.Image", "Save"),
    ];

    private static readonly ImmutableArray<(string Type, string Member)> s_decoders = [
        ("SkiaSharp.SKImage", "FromEncodedData"), ("SkiaSharp.SKBitmap", "Decode"), ("SkiaSharp.SKCodec", "Create"), ("System.Drawing.Image", "FromStream"),
        ("Eto.Drawing.Bitmap", WellKnownMemberNames.InstanceConstructorName), ("Eto.Drawing.Icon", WellKnownMemberNames.InstanceConstructorName),
        ("System.Drawing.Bitmap", WellKnownMemberNames.InstanceConstructorName),
    ];

    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? stream = types.Resolved(typeof(Stream));
        ImmutableArray<IMethodSymbol> encoders = [.. s_encoders.SelectMany(row => Members(types.GetOrCreateTypeByMetadataName(row.Type), row.Member))];
        ImmutableArray<IMethodSymbol> decoders = [.. s_decoders.SelectMany(row => Members(types.GetOrCreateTypeByMetadataName(row.Type), row.Member))
            .Where(method => method.MethodKind is not MethodKind.Constructor
                || method.Parameters.Any(parameter => Same(parameter.Type, stream) || parameter.Type is IArrayTypeSymbol { ElementType.SpecialType: SpecialType.System_Byte }))];
        ControlFlow flow = ControlFlow.For(compilation);
        ImmutableArray<(IInvocationOperation? Encoder, ISymbol? Carrier)> Traced(IOperation decode, CancellationToken token) => [
            .. ControlFlow.Trace<ControlFlow.Value, (IInvocationOperation? Encoder, ISymbol? Carrier)>(
                decode.ChildOperations.OfType<IArgumentOperation>().Select(static argument => ControlFlow.At(argument.Value)), current => (
                    current.Operation.DescendantsAndSelf().Where(static part => part is ILocalReferenceOperation or IFlowCaptureReferenceOperation)
                        .SelectMany(part => flow.Values(current.With(part), token)).Where(static definition => definition.HasValue).Select(static definition => definition.Value),
                    current.Operation.DescendantsAndSelf().SelectMany<IOperation, (IInvocationOperation? Encoder, ISymbol? Carrier)>(part => part switch {
                        IInvocationOperation call when Among(call.TargetMethod, encoders) => [(call, null)],
                        ILocalReferenceOperation { Local: var local } => [(null, local)],
                        _ => [],
                    })),
                depthFirst: true, token),
        ];
        return encoders.IsEmpty || decoders.IsEmpty ? [] : [new Rule.Operations<IOperation>([OperationKind.Invocation, OperationKind.ObjectCreation], (operation, analysis) =>
            Target(operation) is IMethodSymbol decoder && Among(decoder, decoders) && Traced(operation, analysis.CancellationToken) is var seen
            && (seen.Select(static held => held.Encoder).OfType<IInvocationOperation>().FirstOrDefault()
                ?? Root(operation).DescendantsAndSelf().OfType<IInvocationOperation>()
                    .FirstOrDefault(call => Among(call.TargetMethod, encoders) && call.Arguments.Any(argument => Variable(Stripped(argument.Value)) is { } held && seen.Any(found => Same(found.Carrier, held))))) is { } encoder
                ? [Diagnostic.Create(Descriptors.EncodedHandoff, operation.Syntax.GetLocation(), Label(decoder), Label(encoder.TargetMethod))]
                : [])];
    }
}
