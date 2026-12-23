using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.Projections;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public sealed partial class IntermediateValueRule {
    private static AnalyzerAction.MemberReference? Sequences(CompilationStart host) {
        if (host.Members("M:Microsoft.IO.RecyclableMemoryStream.GetBuffer") is not { IsEmpty: false } buffers
            || host.Members("M:Microsoft.IO.RecyclableMemoryStream.GetReadOnlySequence").OfType<IMethodSymbol>().FirstOrDefault() is not { } sequence)
            return null;

        INamedTypeSymbol? index = host.Type("T:System.Index");
        ImmutableArray<ISymbol> spans = host.Members($"O:{typeof(MemoryExtensions).FullName}.{nameof(MemoryExtensions.AsSpan)}");
        ImmutableArray<ISymbol> lengths = host.Members("P:Microsoft.IO.RecyclableMemoryStream.Length");
        IMethodSymbol? toArray = host.Members("O:System.Buffers.BuffersExtensions.ToArray").OfType<IMethodSymbol>().FirstOrDefault();
        ImmutableArray<ISymbol> hashes = host.Members(
            "O:System.IO.Hashing.XxHash32.HashToUInt32", "O:System.IO.Hashing.XxHash64.HashToUInt64", "O:System.IO.Hashing.XxHash3.HashToUInt64",
            "O:System.IO.Hashing.XxHash128.HashToUInt128", "O:System.IO.Hashing.Crc32.HashToUInt32", "O:System.IO.Hashing.Crc64.HashToUInt64");
        IOperation? Origin(IOperation value, DataFlow flow)
            => flow.ReachingDefinitions(value, definition
                => definition is IConversionOperation { OperatorMethod.ContainingType: var owner, Operand: var operand } && IsSame(owner, index) ? operand : null) is [var origin] ? origin : null;
        (IOperation Slice, IOperation? Start, IOperation? End)? Slice(IOperation read)
            => read.Parent switch {
                IImplicitIndexerReferenceOperation { Argument: IRangeOperation range } slice => (slice, range.LeftOperand, range.RightOperand),
                IArrayElementReferenceOperation { Indices: [IRangeOperation range] } slice => (slice, range.LeftOperand, range.RightOperand),
                _ => ExplicitParent(read) is IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation { Arguments.Length: 3 } span }
                    && IsOneOf(span.TargetMethod, spans) && ExplicitParent(span) is IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation hash }
                    && IsOneOf(hash.TargetMethod, hashes)
                        ? (span, Argument(span, ordinal: 1), Argument(span, ordinal: 2))
                        : null,
            };
        bool IsUnchanged(ISymbol stream, IOperation slice, ImmutableArray<IOperation> reads, DataFlow flow)
            => stream is ILocalSymbol or IParameterSymbol
            && References(slice, stream).Where(static use => !IsInside<INameOfOperation>(use)).All(use => ContainingBody(use) == ContainingBody(slice) && ExplicitParent(use) switch {
                IPropertyReferenceOperation read when !IsWrite(read) => true,
                IInvocationOperation call when IsOneOf(call.TargetMethod, buffers) => true,
                (IPropertyReferenceOperation or IInvocationOperation or IArgumentOperation { Parent: IInvocationOperation }) and var consumer
                    => (consumer is IArgumentOperation { Parent: { } call } ? call : consumer) is var change
                    && reads.All(origin => !flow.Reaches(origin, change, static _ => false) || !flow.Reaches(change, slice, step => step.Syntax == origin.Syntax)),
                _ => false,
            });
        bool IsWhole(IInvocationOperation buffer, ISymbol stream, IOperation read, DataFlow flow)
            => Slice(read) is (var slice, var start, { } end)
            && (start is null || Origin(start, flow)?.ConstantValue.Value is 0)
            && Origin(end, flow) is IPropertyReferenceOperation { Instance: { } measured } length && IsOneOf(length.Property, lengths) && IsSame(DeclaredOperations.ReadOnlyVariable(measured), stream)
            && ((read == buffer && end.Syntax.Span.Contains(length.Syntax.Span)) || IsUnchanged(stream, slice, [buffer, length], flow));

        return PartialReads(host, buffers, (operation, analysis)
            => operation is IInvocationOperation { Instance: { } instance } buffer && DeclaredOperations.ReadOnlyVariable(instance) is { } stream
                && Usages(buffer) is [var first, ..] reads && Slice(first) is (var slice, _, { } end)
                && host.Flow(buffer, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && reads.All(read => IsWhole(buffer, stream, read, flow))
                    ? (buffer.Syntax.GetLocation(), buffer.TargetMethod.Name,
                        slice == first.Parent ? $"copy `{sequence.Name}` into the final array" : $"hash each segment of `{sequence.Name}`",
                        slice == buffer.Parent && toArray is not null && end.DescendantsAndSelf().Any(part => IsOneOf(TargetSymbol(part), lengths))
                            ? [Edits.Replace(slice.Syntax, $"{instance}.{sequence}().{toArray}()")]
                            : [])
                    : null);
    }

    private static AnalyzerAction.MemberReference? Rasters(CompilationStart host) {
        if (host.Members(MemberRole.ImageEncoder) is not { IsEmpty: false } encoders
            || host.Members(MemberRole.ImageDecoder) is not { IsEmpty: false } rawDecoders)
            return null;

        INamedTypeSymbol? stream = host.Type(typeof(Stream));
        ImmutableArray<ISymbol> formats = host.Members(MemberRole.PngFormat);
        ImmutableArray<ISymbol> decoders = [
            .. rawDecoders.Where(member => member is not IMethodSymbol { MethodKind: MethodKind.Constructor } constructor
                || constructor.Parameters.Any(parameter => IsSame(parameter.Type, stream) || parameter.Type is IArrayTypeSymbol { ElementType.SpecialType: SpecialType.System_Byte })),
        ];
        ImmutableArray<ISymbol> copies = host.Members(
            $"O:{typeof(MemoryStream).FullName}.{nameof(MemoryStream.ToArray)}", $"O:{typeof(MemoryStream).FullName}.{nameof(MemoryStream.GetBuffer)}",
            "O:SkiaSharp.SKData.ToArray", "O:SkiaSharp.SKData.AsSpan", "O:SkiaSharp.SKData.AsStream");
        ImmutableArray<IMethodSymbol> writes = GetMethods(
            stream, nameof(Stream.SetLength), nameof(Stream.Write), nameof(Stream.WriteByte), nameof(Stream.WriteAsync), nameof(Stream.BeginWrite));
        ImmutableArray<IMethodSymbol> streamCopies = GetMethods(stream, nameof(Stream.CopyTo), nameof(Stream.CopyToAsync));
        bool IsStream(ITypeSymbol? type) => stream is not null && InheritsFrom(type, stream);
        bool IsFormat(IArgumentOperation argument, ISymbol format)
            => argument.Parameter is { Type: var type } && (IsSame(type, format) || (IsSame(type, format.ContainingType)
                && (format is IFieldSymbol { HasConstantValue: true, ConstantValue: var constant } && argument.Value.ConstantValue is { HasValue: true, Value: var value }
                    ? Equals(value, constant)
                    : IsSame(TargetSymbol(SkipConversions(argument.Value)), format))));
        bool HasOrigin(IOperation input, IOperation origin, DataFlow flow)
            => flow.ReachingDefinitions(input).Any(definition => definition == origin
                || (definition is IParameterReferenceOperation { Parameter: var parameter } && origin is IParameterReferenceOperation { Parameter: var other } && IsSame(parameter, other)));
        bool Encodes(IInvocationOperation call, IOperation target, DataFlow flow)
            => IsOneOf(call.TargetMethod, encoders) && call.Arguments.Any(output => IsStream(output.Parameter?.Type) && HasOrigin(output.Value, target, flow));
        bool Overwrites(IInvocationOperation call, IOperation target, DataFlow flow)
            => (call.Instance is { } receiver && OverriddenMembersAndSelf(call.TargetMethod).Any(method => IsOneOf(method, writes)) && HasOrigin(receiver, target, flow))
            || (OverriddenMembersAndSelf(call.TargetMethod).Any(method => IsOneOf(method, streamCopies)) && Argument(call, 0) is { } destination && HasOrigin(destination, target, flow));
        IInvocationOperation? Encoder(IOperation decoder, DataFlow flow)
            => (from argument in decoder.ChildOperations.OfType<IArgumentOperation>()
                from origin in flow.ReachingDefinitions(argument.Value, value
                    => value is IInvocationOperation { Instance: { } source, TargetMethod: var method } && IsOneOf(method, copies) ? source : null)
                from encoder in origin switch {
                    IInvocationOperation call when IsOneOf(call.TargetMethod, encoders) => [call],
                    { Type: var type } when IsStream(type) => flow.Before(decoder, step
                        => step is IInvocationOperation call && (Encodes(call, origin, flow) || Overwrites(call, origin, flow))).Nearest
                        .OfType<IInvocationOperation>().Where(call => Encodes(call, origin, flow)),
                    _ => [],
                }
                where encoder.Arguments.Any(option => formats.Any(format => IsFormat(option, format)))
                select encoder).FirstOrDefault();
        return PartialReads(host, decoders, (operation, analysis)
            => operation is not IMethodReferenceOperation && TargetSymbol(operation) is IMethodSymbol decoder
                && Encoder(operation, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)) is { } encoder
                    ? (operation.Syntax.GetLocation(), DisplayName(encoder.TargetMethod), $"copy the pixels between the rasters in place of `{DisplayName(decoder)}`", [])
                    : null);
    }
}
