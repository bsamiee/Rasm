using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Text;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TrySiblingAnalyzer() : RuleAnalyzer(Descriptors.s_trySibling) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ControlFlow flow = ControlFlow.For(compilation);
        INamedTypeSymbol? binary = types.GetOrCreateTypeByMetadataName("System.Buffers.Binary.BinaryPrimitives");
        INamedTypeSymbol? settings = types.GetOrCreateTypeByMetadataName("Rhino.PersistentSettings");
        ImmutableArray<IMethodSymbol> selecting = Members(types.Resolved(typeof(Enumerable)), nameof(Enumerable.Select));
        ImmutableArray<INamedTypeSymbol> parsed = types.Present(
            "System.Boolean", "System.Byte", "System.Char", "System.DateOnly", "System.DateTime", "System.DateTimeOffset", "System.Decimal",
            "System.Double", "System.Enum", "System.Guid", "System.Half", "System.Int16", "System.Int32", "System.Int64", "System.Int128",
            "System.Numerics.BigInteger", "System.SByte", "System.Single", "System.TimeOnly", "System.TimeSpan", "System.UInt16", "System.UInt32",
            "System.UInt64", "System.UInt128", "System.Version");
        ImmutableArray<INamedTypeSymbol> wide = types.Present("System.Int128", "System.UInt128");
        INamedTypeSymbol? half = types.GetOrCreateTypeByMetadataName("System.Half");
        ImmutableArray<INamedTypeSymbol> indexed = types.Present(
            "System.Collections.Generic.Dictionary`2", "System.Collections.Generic.IDictionary`2", "System.Collections.Generic.IReadOnlyDictionary`2",
            "System.Collections.Generic.SortedDictionary`2", "System.Collections.Generic.SortedList`2", "System.Collections.ObjectModel.ReadOnlyDictionary`2",
            "System.Collections.Concurrent.ConcurrentDictionary`2", "System.Collections.Immutable.ImmutableDictionary`2", "System.Collections.Immutable.IImmutableDictionary`2",
            "System.Collections.Immutable.ImmutableSortedDictionary`2", "System.Collections.Frozen.FrozenDictionary`2", "LanguageExt.HashMap`2",
            "LanguageExt.HashMap`3", "LanguageExt.Map`2", "LanguageExt.Map`3", "Rhino.Collections.ArchivableDictionary");
        ConcurrentDictionary<IMethodSymbol, IMethodSymbol?> siblings = new(SymbolEqualityComparer.Default);
        static IMethodSymbol? Sibling(IMethodSymbol method) => (
            from candidate in method.ContainingType.GetMembers(method.MethodKind is MethodKind.PropertyGet ? "TryGetValue" : $"Try{method.Name}").OfType<IMethodSymbol>()
            where candidate.Arity == method.Arity && candidate.IsStatic == method.IsStatic && candidate.Parameters.Length == method.Parameters.Length + 1
            let tried = candidate.IsGenericMethod ? candidate.Construct([.. method.TypeArguments]) : candidate
            where tried is { ReturnType.SpecialType: SpecialType.System_Boolean, Parameters: [.., { RefKind: RefKind.Out, Type: var result }] }
                && SymbolEqualityComparer.Default.Equals(result, method.ReturnType)
                && method.Parameters.Zip(tried.Parameters, static (held, other) => held.RefKind == other.RefKind && SymbolEqualityComparer.Default.Equals(held.Type, other.Type)).All(static same => same)
            select tried).FirstOrDefault();
        bool Incoming(IOperation operation, CancellationToken token)
            => ControlFlow.Trace<ControlFlow.Value, bool>([ControlFlow.At(Stripped(operation))], current => current.Operation switch {
                IParameterReferenceOperation {
                    Parameter.ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Ordinary }
                        or IMethodSymbol { MethodKind: MethodKind.Constructor, DeclaredAccessibility: not Accessibility.Private },
                } => ([], [true]),
                ILocalReferenceOperation or IConversionOperation { OperatorMethod: null } or IFlowCaptureReferenceOperation =>
                    (flow.Sources(current, token).Where(static held => held.HasValue).Select(static held => held.Value), []),
                _ => ([], []),
            }, depthFirst: false, token).Any();
        static bool SameOperand(IOperation first, IOperation second)
            => (Stripped(first), Stripped(second)) switch {
                ( { ConstantValue: { HasValue: true, Value: var a }, Type: var firstType }, { ConstantValue: { HasValue: true, Value: var b }, Type: var secondType }) =>
                    SymbolEqualityComparer.Default.Equals(firstType, secondType) && Equals(a, b),
                (var a, var b) => Same(Variable(a), Variable(b)),
            };
        bool GuardedIndex(IPropertyReferenceOperation read, IOperation receiver, IOperation key, CancellationToken token)
            => Stable(receiver) && (Stripped(key).ConstantValue.HasValue || Stable(key))
            && flow.Guarded(read, (condition, holds) => holds && Stripped(condition.Operation) is IInvocationOperation { Instance: { } checkedMap } call
                && Same(call.TargetMethod.ContainingType, read.Property.ContainingType) && call.TargetMethod.Name is "ContainsKey" or "TryGetValue"
                && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0) is { Value: var checkedKey }
                && SameOperand(receiver, checkedMap) && SameOperand(key, checkedKey), token);
        bool SelectedKey(IPropertyReferenceOperation read, IOperation receiver, IOperation key)
            => Variable(Stripped(key)) is IParameterSymbol { Ordinal: 0, ContainingSymbol: var owner }
            && Ancestor<IAnonymousFunctionOperation>(read, static _ => true) is {
                Symbol: var selector, Parent: IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation selected } }, Body: var body,
            } && Same(owner, selector) && Sole(body) == read && Among(selected.TargetMethod, selecting)
            && Receiver(selected) is { } source && Stripped(source) is IPropertyReferenceOperation { Instance: { } selectedMap, Property: { Name: "Keys", ContainingType: var map } }
            && Same(map, read.Property.ContainingType) && SameOperand(receiver, selectedMap);
        int Width(ITypeSymbol result) => result.SpecialType switch {
            SpecialType.System_Byte or SpecialType.System_SByte => sizeof(byte),
            SpecialType.System_Int16 or SpecialType.System_UInt16 or SpecialType.System_Char => sizeof(short),
            SpecialType.System_Int32 or SpecialType.System_UInt32 or SpecialType.System_Single => sizeof(int),
            SpecialType.System_Int64 or SpecialType.System_UInt64 or SpecialType.System_Double => sizeof(long),
            _ when Same(result, half) => sizeof(short),
            _ when Among(result, wide) => 2 * sizeof(long),
            _ => 0,
        };
        static bool Stable(IOperation value) => Variable(value) is { } variable
            && variable is not (ILocalSymbol { RefKind: not RefKind.None } or IParameterSymbol { RefKind: not RefKind.None })
            && !Root(value).Descendants().Any(candidate => Same(Variable(candidate), variable) && Written(candidate));
        static bool AtLeast(IOperation length, IOperation threshold, IOperation supplied, BinaryOperatorKind test, bool holds, int width)
            => length is IPropertyReferenceOperation { Instance: { } measured, Property.Name: nameof(ReadOnlySpan<>.Length) }
            && threshold.ConstantValue is { HasValue: true, Value: int limit }
            && SameOperand(supplied, measured) && ((test, holds) switch {
                (BinaryOperatorKind.GreaterThanOrEqual, true) or (BinaryOperatorKind.LessThan, false) => limit >= width,
                (BinaryOperatorKind.GreaterThan, true) or (BinaryOperatorKind.LessThanOrEqual, false) => limit >= width - 1,
                (BinaryOperatorKind.Equals, true) or (BinaryOperatorKind.NotEquals, false) => limit >= width,
                _ => false,
            });
        static BinaryOperatorKind Reversed(BinaryOperatorKind test) => test switch {
            BinaryOperatorKind.GreaterThanOrEqual => BinaryOperatorKind.LessThanOrEqual,
            BinaryOperatorKind.GreaterThan => BinaryOperatorKind.LessThan,
            BinaryOperatorKind.LessThanOrEqual => BinaryOperatorKind.GreaterThanOrEqual,
            BinaryOperatorKind.LessThan => BinaryOperatorKind.GreaterThan,
            _ => test,
        };
        bool ShortRead(IInvocationOperation read, IMethodSymbol method, CancellationToken token)
            => read.Arguments is [var source] && Width(method.ReturnType) is > 0 and var width && (Stripped(source.Value) switch {
                IUtf8StringOperation literal => Encoding.UTF8.GetByteCount(literal.Value) < width,
                IArrayCreationOperation { DimensionSizes: [{ ConstantValue: { HasValue: true, Value: int length } }] } => length < width,
                ICollectionExpressionOperation literal when literal.Elements.All(static item => item is not ISpreadOperation) => literal.Elements.Length < width,
                var supplied => Incoming(supplied, token) && !(Stable(supplied) && flow.Guarded(read, (condition, holds) =>
                    condition.Operation is IBinaryOperation { LeftOperand: var left, RightOperand: var right, OperatorKind: var test }
                    && (AtLeast(left, right, supplied, test, holds, width)
                        || AtLeast(right, left, supplied, Reversed(test), holds, width)), token)),
            });
        static bool RefusesWith(IOperation body, IMethodSymbol method, IMethodSymbol sibling)
            => (body is IBlockOperation { Operations: [IReturnOperation { ReturnedValue: { } value }] } ? value : body) is IConditionalOperation {
                Condition: IInvocationOperation { TargetMethod: var tried } condition,
                WhenTrue: { } result, WhenFalse: { } refusal,
            } && Same(tried, sibling) && Stripped(refusal) is IThrowOperation
            && condition.Arguments.FirstOrDefault(argument => argument.Parameter?.Ordinal == method.Parameters.Length) is { Value: var output }
            && Same(Variable(Stripped(result)), Variable(output is IDeclarationExpressionOperation declared ? declared.Expression : output))
            && condition.Arguments.All(argument => argument.Parameter?.Ordinal == method.Parameters.Length
                || (Stripped(argument.Value) is IParameterReferenceOperation held && held.Parameter.Ordinal == argument.Parameter?.Ordinal));
        return [new Rule.Census<(IOperation Use, IMethodSymbol Method, IMethodSymbol Sibling)>(
            [OperationKind.Invocation, OperationKind.PropertyReference], (operation, analysis) =>
            (operation switch {
                IInvocationOperation { TargetMethod: { ReturnsVoid: false, MethodKind: MethodKind.Ordinary } called } => called.ReducedFrom ?? called,
                IPropertyReferenceOperation { Property: { IsIndexer: true, GetMethod: { } getter }, Instance: not null } read when !Written(read) && Among(getter.ContainingType, indexed) => getter,
                _ => null,
            }) is { } method && siblings.GetOrAdd(method, Sibling) is { } sibling
            && !Same(Enclosing(analysis.ContainingSymbol), sibling)
            && compilation.IsSymbolAccessibleWithin(sibling, analysis.ContainingSymbol.ContainingType ?? (ISymbol)compilation.Assembly)
            && (operation switch {
                IPropertyReferenceOperation { Instance: { } receiver, Arguments: [var key] } read =>
                    Incoming(receiver, analysis.CancellationToken) && !GuardedIndex(read, receiver, key.Value, analysis.CancellationToken) && !SelectedKey(read, receiver, key.Value),
                IInvocationOperation read when Same(method.ContainingType, binary) => ShortRead(read, method, analysis.CancellationToken),
                IInvocationOperation read when Same(method.ContainingType, settings) =>
                    read.Instance is { } receiver && Incoming(receiver, analysis.CancellationToken),
                IInvocationOperation parse when method.Name is nameof(int.Parse) && Among(method.ContainingType, parsed) =>
                    Receiver(parse) is { } input && Incoming(input, analysis.CancellationToken),
                IInvocationOperation called => Sourced(method) && called.Arguments.Any(argument => Incoming(argument.Value, analysis.CancellationToken)),
                _ => false,
            })
                ? [(method.OriginalDefinition, (operation, method, sibling))]
                : [],
            static _ => [],
            static (ledger, _) =>
                from calls in ledger.Seen
                let bodies = ledger.Bodies(calls.Key)
                from candidate in calls.Value
                where !Sourced(candidate.Method) || bodies.Any(body => RefusesWith(body, candidate.Method, candidate.Sibling))
                select Diagnostic.Create(Descriptors.s_trySibling, candidate.Use.Syntax.GetLocation(), candidate.Use.Syntax, candidate.Sibling.Name))];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EncodedHandoffAnalyzer() : RuleAnalyzer(Descriptors.s_encodedHandoff) {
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
        INamedTypeSymbol? pngOptions = types.GetOrCreateTypeByMetadataName("SkiaSharp.SKPngEncoderOptions");
        ImmutableArray<ISymbol> pngFormats = [.. types.Present("SkiaSharp.SKEncodedImageFormat", "Eto.Drawing.ImageFormat", "System.Drawing.Imaging.ImageFormat")
            .SelectMany(static format => format.GetMembers("Png")).Where(static member => !Sourced(member))];
        ImmutableArray<IMethodSymbol> encoders = [.. s_encoders.SelectMany(row => Members(types.GetOrCreateTypeByMetadataName(row.Type), row.Member))];
        ImmutableArray<IMethodSymbol> decoders = [.. s_decoders.SelectMany(row => Members(types.GetOrCreateTypeByMetadataName(row.Type), row.Member))
            .Where(method => method.MethodKind is not MethodKind.Constructor
                || method.Parameters.Any(parameter => Same(parameter.Type, stream) || parameter.Type is IArrayTypeSymbol { ElementType.SpecialType: SpecialType.System_Byte }))];
        ImmutableArray<IMethodSymbol> copies = [
            .. Members(types.Resolved(typeof(MemoryStream)), nameof(MemoryStream.ToArray), nameof(MemoryStream.GetBuffer)),
            .. Members(types.GetOrCreateTypeByMetadataName("SkiaSharp.SKData"), nameof(MemoryStream.ToArray), "AsSpan", "AsStream"),
        ];
        ControlFlow flow = ControlFlow.For(compilation);
        bool Streamed(ITypeSymbol? type) => stream is not null && Derives(type, stream);
        bool Png(IInvocationOperation call) => call.Arguments.Any(argument => Same(argument.Parameter?.Type, pngOptions)
            || pngFormats.Any(format => Same(argument.Parameter?.Type, format.ContainingType) && format switch {
                IFieldSymbol { HasConstantValue: true } field when argument.Value.ConstantValue is { HasValue: true } supplied
                    => Equals(supplied.Value, field.ConstantValue),
                _ => Stripped(argument.Value) is IMemberReferenceOperation reference && Same(reference.Member, format),
            }));
        ImmutableArray<IMethodSymbol> writes = Members(stream, nameof(Stream.SetLength), nameof(Stream.Write), nameof(Stream.WriteByte), nameof(Stream.WriteAsync), nameof(Stream.BeginWrite));
        bool Carrier(ControlFlow.Value input, ControlFlow.Value observed, CancellationToken token)
            => flow.Origins(input, token).Any(origin =>
                origin.Originates(observed, token)
                || (origin.Operation is IParameterReferenceOperation sent && observed.Operation is IParameterReferenceOperation read && Same(sent.Parameter, read.Parameter)));
        (IEnumerable<(ControlFlow.Value Value, IOperation Read)> Sources, IEnumerable<(ControlFlow.Value Value, IOperation Read)> Ends)
            Sources((ControlFlow.Value Value, IOperation Read) current, CancellationToken token)
            => current.Value.Operation switch {
                IInvocationOperation { Instance: { } source } call when Among(call.TargetMethod, copies) => ([(current.Value.With(source), call)], []),
                _ => flow.Sources(current.Value, token) switch {
                    var sources => (sources.Where(static source => source.HasValue).Select(source => (source.Value, current.Read)),
                        sources.Any(static source => !source.HasValue) ? [current] : []),
                },
            };
        IInvocationOperation? Encoder(IOperation decoder, CancellationToken token)
            => (from argument in decoder.ChildOperations.OfType<IArgumentOperation>()
                from observed in ControlFlow.Trace<(ControlFlow.Value Value, IOperation Read), (ControlFlow.Value Value, IOperation Read)>(
                    [(ControlFlow.At(argument.Value), decoder)], current => Sources(current, token), depthFirst: false, token)
                from encoded in observed.Value.Operation switch {
                    IInvocationOperation call when Among(call.TargetMethod, encoders) => [call],
                    { Type: var type } when Streamed(type) && flow.Find(observed.Read, token) is { } scope =>
                        scope.Reaches(
                            from site in scope.Located(observed.Read) from state in scope.StatesByBlock[site.Block] select (state, site.Before),
                            (state, before) => (from prior in scope.Events[scope.States[state].Block].Take(before).Reverse().OfType<IInvocationOperation>()
                                                let encoded = Among(prior.TargetMethod, encoders) && prior.Arguments.Any(output => Streamed(output.Parameter?.Type)
                                                    && Carrier(new ControlFlow.Value(output.Value, (scope, state)), observed.Value, token))
                                                let overwritten = !encoded && prior.Instance is { } target && Overridden(prior.TargetMethod).Any(method => Among(method, writes))
                                                    && Carrier(new ControlFlow.Value(target, (scope, state)), observed.Value, token)
                                                where encoded || overwritten
                                                select (Found: true, Value: (Encoded: encoded, Call: prior))).FirstOrDefault(),
                            token).Where(static hit => hit.Encoded).Select(static hit => hit.Call),
                    _ => [],
                }
                where Png(encoded)
                select encoded).FirstOrDefault();
        return encoders.IsEmpty || decoders.IsEmpty ? [] : [new Rule.Operations<IOperation>([OperationKind.Invocation, OperationKind.ObjectCreation], (operation, analysis) =>
            Target(operation) is IMethodSymbol decoder && Among(decoder, decoders) && Encoder(operation, analysis.CancellationToken) is { } encoder
                ? [Diagnostic.Create(Descriptors.s_encodedHandoff, operation.Syntax.GetLocation(), Label(decoder), Label(encoder.TargetMethod))]
                : [])];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CoalescedStreamAnalyzer() : RuleAnalyzer(Descriptors.s_coalescedStream) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? pooled = types.GetOrCreateTypeByMetadataName("Microsoft.IO.RecyclableMemoryStream");
        INamedTypeSymbol? index = types.GetOrCreateTypeByMetadataName("System.Index");
        ImmutableArray<IMethodSymbol> buffers = Members(pooled, nameof(MemoryStream.GetBuffer));
        ImmutableArray<IMethodSymbol> spans = Members(types.GetOrCreateTypeByMetadataName("System.MemoryExtensions"), nameof(MemoryExtensions.AsSpan));
        ImmutableArray<IMethodSymbol> hashes = [.. types.Present("System.IO.Hashing.XxHash64", "System.IO.Hashing.XxHash3", "System.IO.Hashing.XxHash128", "System.IO.Hashing.Crc32", "System.IO.Hashing.Crc64")
            .SelectMany(static type => Members(type, "HashToUInt32", "HashToUInt64", "HashToUInt128"))];
        return buffers.IsEmpty || Members(pooled, "GetReadOnlySequence").IsEmpty ? [] : [
            new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (buffer, _) =>
                Among(buffer.TargetMethod, buffers)
                && buffer.Instance is { } instance
                && StableStream(instance) is { } stream
                && (buffer.Parent switch {
                    IImplicitIndexerReferenceOperation { Argument: IRangeOperation { LeftOperand: null, RightOperand: { } end } }
                        when LengthOf(end, stream, pooled, index) => "copy into the final array once",
                    IArrayElementReferenceOperation { Indices: [IRangeOperation { LeftOperand: null, RightOperand: { } end }] }
                        when LengthOf(end, stream, pooled, index) => "copy into the final array once",
                    _ => Ancestor<IInvocationOperation>(buffer, call => Among(call.TargetMethod, spans)) is { } span
                        && span.Arguments.Length is 3 && Receiver(span) is { } array && Stripped(array) == buffer
                        && span.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1)?.Value.ConstantValue.Value is 0
                        && span.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 2) is { Value: var length }
                        && LengthOf(length, stream, pooled, index)
                        && Ancestor<IArgumentOperation>(span, static _ => true) is { Parent: IInvocationOperation hash } input
                        && Among(hash.TargetMethod, hashes) && input.Parameter?.Ordinal is 0
                        && Chain(span.Parent, static parent => parent.Parent).TakeWhile(parent => parent != input)
                            .All(static parent => parent is IConversionOperation { IsImplicit: true } or IParenthesizedOperation)
                            ? "hash each segment"
                            : null,
                }) is { } replacement
                    ? [Diagnostic.Create(Descriptors.s_coalescedStream, buffer.Syntax.GetLocation(), replacement)]
                    : []),
        ];
    }

    private static bool LengthOf(IOperation operation, ISymbol stream, INamedTypeSymbol? pooled, INamedTypeSymbol? index)
        => Chain(operation, held => held switch {
            IConversionOperation { OperatorMethod: null, Type.SpecialType: SpecialType.System_Int32 } conversion => conversion.Operand,
            IConversionOperation { IsImplicit: true, OperatorMethod: { } member } conversion when Same(member.ContainingType, index) => conversion.Operand,
            IParenthesizedOperation parens => parens.Operand,
            _ => null,
        }).Last() is IPropertyReferenceOperation { Property.Name: nameof(Stream.Length), Instance: { } receiver } end
            && Same(end.Property.ContainingType, pooled) && Same(StableStream(receiver), stream);

    private static ISymbol? StableStream(IOperation instance)
        => Stripped(instance) switch {
            ILocalReferenceOperation { Local.RefKind: RefKind.None } local => local.Local,
            IParameterReferenceOperation { Parameter.RefKind: RefKind.None } parameter => parameter.Parameter,
            IFieldReferenceOperation { Field: { IsReadOnly: true, RefKind: RefKind.None } field, Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } => field,
            _ => null,
        };
}
