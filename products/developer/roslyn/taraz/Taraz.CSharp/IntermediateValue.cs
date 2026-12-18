using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class IntermediateValueRule() : CompilationStartAnalyzer(Descriptors.IntermediateValue) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => new AnalyzerAction?[] { Spectra(host), Derivatives(host), Partitions(host), Sequences(host), Rasters(host), Quantities(host), Windows(host) }.OfType<AnalyzerAction>();

    private static AnalyzerAction.MemberReference? PartialReads(CompilationStart host, ImmutableArray<ISymbol> members,
        Func<IOperation, OperationAnalysisContext, (Location Site, string Member, string Remedy, ImmutableArray<Edit> Edits)?> read)
        => members.IsEmpty ? null : new(members, (operation, analysis)
            => operation.SemanticModel is { } model && !IsCapturedAsSyntax(operation, host) && read(operation, analysis) is (var site, var member, var remedy, var edits)
                ? [Descriptors.IntermediateValue.With(site, model, edits, analysis.CancellationToken, member, remedy)]
                : []);

    // --- [NUMERICS]

    private static AnalyzerAction.MemberReference? Spectra(CompilationStart host) {
        if (host.Type("T:MathNet.Numerics.LinearAlgebra.Matrix`1") is not { } package) return null;

        ImmutableArray<ISymbol> spectrum = host.Members(
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.S",
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.Rank",
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.L2Norm",
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.ConditionNumber");
        return PartialReads(host, host.Members("M:MathNet.Numerics.LinearAlgebra.Matrix`1.Svd(System.Boolean)"), (operation, _)
            => operation is IInvocationOperation {
                Arguments: [{ Parameter: { } choice, Value: { ConstantValue: { HasValue: true, Value: true } } vectors } argument],
            } call
                && InAssemblyOf(call.TargetMethod, package)
                && Usages(call) is { IsEmpty: false } reads
                && reads.All(read => AccessedProperty(read) is { } part && OverriddenMembersAndSelf(part.Property).Any(member => IsOneOf(member, spectrum)))
                    ? (NameLocation(call), call.TargetMethod.Name, $"pass `{choice.Name}: false`",
                        argument.ArgumentKind is ArgumentKind.Explicit ? [Edits.Replace(vectors.Syntax, $"false")] : [])
                    : null);
    }

    private static AnalyzerAction.MemberReference? Derivatives(CompilationStart host) {
        if (host.Type("T:HyperJet.DDScalar") is not { } package) return null;

        ImmutableDictionary<ISymbol, (int Size, IMethodSymbol Direct)> extracts = (
            from type in package.ContainingNamespace.GetTypeMembers()
            where InAssemblyOf(type, package) && type.IsValueType && type.TypeParameters.Length is 1
            from size in type.GetMembers("Size").OfType<IFieldSymbol>().Where(static field => field.IsConst).Select(static field => field.ConstantValue).OfType<int>()
            where size > 0
            let scalar = type.TypeParameters[0]
            from form in new[] { (Extract: "GetGradient", Read: "G", Rank: 1), (Extract: "GetHessian", Read: "H", Rank: 2) }
            from read in GetMethods(type, form.Read)
            where read.IsReadOnly && IsSame(read.ReturnType, scalar) && read.Parameters.Length == form.Rank
                && read.Parameters.All(static parameter => parameter.Type.SpecialType is SpecialType.System_Int32 && parameter.RefKind is RefKind.None)
            from extract in GetMethods(type, form.Extract)
            where extract.IsReadOnly && extract.Parameters.IsEmpty && extract.ReturnType is IArrayTypeSymbol { Rank: var rank, ElementType: var component }
                && rank == form.Rank && IsSame(component, scalar)
            select (Extract: (ISymbol)extract, Site: (Size: size, Direct: read)))
            .ToImmutableDictionary(static row => row.Extract, static row => row.Site, SymbolEqualityComparer.Default);
        return PartialReads(host, [.. extracts.Keys], (operation, _)
            => operation is IInvocationOperation { Instance: { } scalar } call
                && Usages(call) is [{ Parent: IArrayElementReferenceOperation element } read] && element.ArrayReference == read
                && extracts.TryGetValue(OriginalDeclaration(call.TargetMethod), out (int Size, IMethodSymbol Direct) extract)
                && element.Indices.Length == extract.Direct.Parameters.Length
                && element.Indices.All(index => index.ConstantValue is { HasValue: true, Value: int position } && position >= 0 && position < extract.Size)
                && !IsWrite(element)
                && Iterate(element.Syntax.Parent, static parent => parent is ParenthesizedExpressionSyntax ? parent.Parent : null).LastOrDefault() is not RefExpressionSyntax
                && ExplicitParent(element) is not (IAddressOfOperation or IArgumentOperation { Parameter.RefKind: not RefKind.None })
                    ? (read == call ? element.Syntax.GetLocation() : NameLocation(call), call.TargetMethod.Name, $"read the coefficient with `{extract.Direct.Name}`",
                        read == call ? [Edits.Replace(element.Syntax, $"{scalar}.{extract.Direct}({element.Indices:,})")] : [])
                    : null);
    }

    private static AnalyzerAction.MemberReference? Partitions(CompilationStart host) {
        if (host.Type("T:QuikGraph.Collections.ForestDisjointSet`1") is null) return null;

        INamedTypeSymbol? graph = host.Type("T:QuikGraph.UndirectedGraph`2");
        INamedTypeSymbol? edge = host.Type("T:QuikGraph.SUndirectedEdge`1");
        ImmutableArray<ISymbol> vertices = host.Members("O:QuikGraph.UndirectedGraph`2.AddVertex", "O:QuikGraph.UndirectedGraph`2.AddVertexRange");
        ImmutableArray<ISymbol> edges = host.Members("O:QuikGraph.UndirectedGraph`2.AddEdge", "O:QuikGraph.UndirectedGraph`2.AddEdgeRange");
        IMethodSymbol? AddMethod(IOperation use, IInvocationOperation partition)
            => ExplicitParent(use) is IInvocationOperation { Instance: { } receiver, TargetMethod: var method } call && SkipConversions(receiver) == use && IsResultDiscarded(call)
                && ContainingBody(use) == ContainingBody(partition) && call.Syntax.SpanStart < partition.Syntax.SpanStart && (IsOneOf(method, vertices) || IsOneOf(method, edges))
                    ? method
                    : null;

        return PartialReads(
            host,
            host.Members("O:QuikGraph.Algorithms.AlgorithmExtensions.ConnectedComponents"),
            (operation, analysis) => operation is IInvocationOperation call && Receiver(call) is { } receiver
                && SkipConversions(receiver) is ILocalReferenceOperation { Local: { Type: INamedTypeSymbol { TypeArguments: [_, var edgeType] } graphType } local } read
                && IsSame(graphType, graph) && IsSame(edgeType, edge)
                && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(read)
                    is [IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: null, Type: var createdType } creation]
                && SymbolEqualityComparer.Default.Equals(createdType, graphType)
                && FirstAncestor<IBlockOperation>(creation)?.Syntax == FirstAncestor<IBlockOperation>(call)?.Syntax
                && References(call, local).Where(use => use != read).Select(use => AddMethod(use, call)).ToImmutableArray() is [{ } first, ..] additions
                && IsOneOf(first, vertices) && additions.Any(method => IsOneOf(method, edges)) && !additions.Contains(null)
                    ? (read.Syntax.GetLocation(), local.Name, "union the pairs with `ForestDisjointSet<T>`", [])
                    : null);
    }

    // --- [BUFFERS]

    private static AnalyzerAction.MemberReference? Sequences(CompilationStart host) {
        if (host.Members("M:Microsoft.IO.RecyclableMemoryStream.GetBuffer") is not { IsEmpty: false } buffers
            || host.Members("M:Microsoft.IO.RecyclableMemoryStream.GetReadOnlySequence").OfType<IMethodSymbol>().FirstOrDefault() is not { } sequence)
            return null;

        INamedTypeSymbol? index = host.Type("T:System.Index");
        RuntimeSymbols runtime = host.Table(static start => new RuntimeSymbols(start));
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
                _ => FirstAncestor<IInvocationOperation>(read, call => IsOneOf(call.TargetMethod, runtime.Spans)) is { Arguments.Length: 3 } span
                    && Receiver(span) is { } array && SkipConversions(array) == read
                    && Iterate(span.Parent, static ancestor => ancestor.Parent).FirstOrDefault(static ancestor => ancestor is not IConversionOperation { IsImplicit: true })
                        is IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation hash }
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
            && Origin(end, flow) is IPropertyReferenceOperation { Instance: { } measured } length && IsOneOf(length.Property, lengths) && IsSame(ReadOnlyVariable(measured), stream)
            && ((read == buffer && end.Syntax.Span.Contains(length.Syntax.Span)) || IsUnchanged(stream, slice, [buffer, length], flow));

        return PartialReads(host, buffers, (operation, analysis)
            => operation is IInvocationOperation { Instance: { } instance } buffer && ReadOnlyVariable(instance) is { } stream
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

    private static ISymbol? ReadOnlyVariable(IOperation instance)
        => SkipConversions(instance) switch {
            ILocalReferenceOperation { Local.RefKind: RefKind.None } local => local.Local,
            IParameterReferenceOperation { Parameter.RefKind: RefKind.None } parameter => parameter.Parameter,
            IFieldReferenceOperation {
                Field: { IsReadOnly: true, RefKind: RefKind.None } field,
                Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
            } => field,
            _ => null,
        };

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

    // --- [QUANTITIES]

    private static AnalyzerAction.MemberReference? Quantities(CompilationStart host) {
        if (host.Members("P:UnitsNet.IQuantity.Value").OfType<IPropertySymbol>().FirstOrDefault() is not { } value) return null;

        ImmutableDictionary<ISymbol, IMethodSymbol> projections = (
            from pair in new[] {
                (Owner: host.Type("T:UnitsNet.QuantityExtensions"), Convert: "ToUnit", Read: "As"),
                (Owner: host.Type("T:UnitsNet.UnitConverter"), Convert: "ConvertToUnit", Read: "ConvertValue"),
            }.Concat(
                from type in value.ContainingNamespace.GetTypeMembers()
                where type is { IsReadOnly: true, IsValueType: true } && InAssemblyOf(type, value.ContainingType)
                select (Owner: (INamedTypeSymbol?)type, Convert: "ToUnit", Read: "As"))
            from convert in GetMethods(pair.Owner, pair.Convert)
            where convert.ReturnType is ITypeParameterSymbol { Ordinal: 0, DeclaringMethod: not null } || IsSame(convert.ReturnType, pair.Owner)
            from read in GetMethods(pair.Owner, pair.Read)
            where read.IsStatic == convert.IsStatic && read.Arity == convert.Arity && read.Parameters.Length == convert.Parameters.Length
                && (read.IsGenericMethod ? read.Construct([.. convert.TypeArguments]) : read).Parameters.Zip(convert.Parameters, static (left, right)
                    => left.RefKind == right.RefKind && SymbolEqualityComparer.Default.Equals(left.Type, right.Type)).All(static matches => matches)
            select (Convert: (ISymbol)convert, Read: read))
            .ToImmutableDictionary(static row => row.Convert, static row => row.Read, SymbolEqualityComparer.Default);
        bool IsScalar(IPropertyReferenceOperation? part)
            => part is { Property: { ContainingType: { IsReadOnly: true, IsValueType: true } quantity } property }
            && InAssemblyOf(quantity, value.ContainingType) && string.Equals(property.Name, value.Name, StringComparison.Ordinal);
        bool Accepts(IMethodSymbol method, ImmutableArray<IArgumentOperation> arguments, int offset)
            => !method.IsStatic && method.Parameters.Length == arguments.Length
            && arguments.All(argument => argument.Parameter is { Ordinal: var ordinal } && ordinal >= offset && ordinal - offset < method.Parameters.Length
                && SymbolEqualityComparer.Default.Equals(method.Parameters[ordinal - offset].Type, argument.Value.Type));

        return PartialReads(host, [.. projections.Keys], (operation, _)
            => operation is IInvocationOperation call && Receiver(call) is { } receiver
                && (call.Instance is null || IsSame(SkipConversions(receiver).Type, call.TargetMethod.ContainingType))
                && projections.TryGetValue(OriginalDeclaration(call.TargetMethod), out IMethodSymbol? projection)
                && Usages(call) is [var first, ..] reads && reads.All(read => IsScalar(AccessedProperty(read))) && AccessedProperty(first) is { Property: var scalar } part
                && call.Arguments.Where(argument => argument.Value != receiver && argument.ArgumentKind is ArgumentKind.Explicit).ToImmutableArray() is var arguments
                && (GetMethods(scalar.ContainingType, projection.Name).FirstOrDefault(method => SymbolEqualityComparer.Default.Equals(method.ReturnType, scalar.Type)
                    && Accepts(method, arguments, call.Instance is null ? 1 : 0)) ?? projection) is var member
                && SymbolEqualityComparer.Default.Equals(member.ReturnType, scalar.Type)
                    ? (first == call ? part.Syntax.GetLocation() : NameLocation(call), call.TargetMethod.Name, $"read the number with `{member.Name}`",
                        first == call ? [Edits.Replace(part.Syntax, $"{receiver}.{member}({arguments:,})")] : [])
                    : null);
    }

    // --- [SEQUENCES]

    private static AnalyzerAction.MemberReference? Windows(CompilationStart host) {
        if (host.Type("T:SuperLinq.SuperEnumerable") is not { } superEnumerable) return null;

        ImmutableArray<IMethodSymbol> fullWindows = GetMethods(superEnumerable, "Window");
        ImmutableArray<IMethodSymbol> windows = [.. fullWindows, .. GetMethods(superEnumerable, "WindowLeft", "WindowRight")];
        ImmutableArray<(IMethodSymbol Window, IMethodSymbol Projection)> projections = [
            .. from window in windows
               where InAssemblyOf(window, superEnumerable) && window is { Arity: 1, Parameters: [_, { Type.SpecialType: SpecialType.System_Int32 }] }
               from projected in windows
               where string.Equals(projected.Name, window.Name, StringComparison.Ordinal)
                   && projected is { Arity: 2, Parameters: [_, { Type.SpecialType: SpecialType.System_Int32 }, { Type.TypeKind: TypeKind.Delegate }] }
               select (window, projected),
        ];
        if (projections.IsEmpty) return null;

        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        INamedTypeSymbol? enumerable = host.Type(typeof(Enumerable));
        INamedTypeSymbol? immutable = host.Type(typeof(ImmutableArray<>));
        IPropertySymbol? item = host.Type(typeof(IList<>))?.GetMembers().OfType<IPropertySymbol>().SingleOrDefault(static property => property.IsIndexer);
        ImmutableArray<IMethodSymbol> views = [.. GetMethods(package.Seq, "AsIterable", "AsEnumerable"), .. GetMethods(enumerable, nameof(Enumerable.AsEnumerable))];
        ImmutableArray<IMethodSymbol> copies = [
            .. GetMethods(enumerable, nameof(Enumerable.ToArray), nameof(Enumerable.ToList)), .. GetMethods(host.Type(typeof(ImmutableArray)), nameof(ImmutableArray.ToImmutableArray)),
        ];
        ImmutableArray<IMethodSymbol> select = GetMethods(enumerable, nameof(Enumerable.Select));
        ImmutableArray<IMethodSymbol> toSeq = GetMethods(package.Prelude, "toSeq");
        IMethodSymbol? strict = GetMethods(package.Seq, "Strict").SingleOrDefault(static method => method.Parameters.IsEmpty);

        bool IsStable(IOperation value)
            => SkipConversions(value) switch {
                IInvocationOperation call when IsSame(call.TargetMethod, strict) => true,
                IInvocationOperation view when IsOneOf(view.TargetMethod, views) && Receiver(view) is { } source => IsStable(source),
                { Type: IArrayTypeSymbol { IsSZArray: true } } => true,
                ICollectionExpressionOperation { Type: var type } when IsSame(type, package.Seq) => true,
                var source => IsSame(source.Type, immutable),
            };

        bool ReadsElements(IOperation operation, IParameterSymbol window, int size)
            => operation switch {
                IParameterReferenceOperation reference => !IsSame(reference.Parameter, window)
                    || (reference.Parent is IPropertyReferenceOperation property && property.Instance == reference && IsSame(property.Property, item)),
                IPropertyReferenceOperation {
                    Instance: IParameterReferenceOperation reference,
                    Arguments: [{ Value.ConstantValue: { HasValue: true, Value: int index } }],
                } property
                    => IsSame(reference.Parameter, window) && IsSame(property.Property, item) && index >= 0 && index < size,
                IBinaryOperation binary => binary.OperatorMethod is null,
                IUnaryOperation unary => unary.OperatorMethod is null,
                IConversionOperation conversion => conversion.OperatorMethod is null,
                IFieldReferenceOperation field => field.Field.IsConst || field.Field.ContainingType.IsTupleType,
                ILocalReferenceOperation or ITupleOperation or ILiteralOperation or IArgumentOperation or IParenthesizedOperation => true,
                _ => false,
            };

        bool IsCopied(IInvocationOperation projected)
            => ExplicitParent(projected) switch {
                ISpreadOperation { Parent: ICollectionExpressionOperation } => true,
                IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation next } => IsOneOf(next.TargetMethod, copies)
                    || (IsOneOf(next.TargetMethod, toSeq) && ExplicitParent(next) is IInvocationOperation { Instance: { } instance, TargetMethod: var method }
                        && SkipConversions(instance) == next && IsSame(method, strict)),
                _ => false,
            };

        return PartialReads(host, [.. projections.Select(static pair => pair.Window)], (operation, _)
            => operation is IInvocationOperation call
                && projections.First(pair => IsSame(pair.Window, call.TargetMethod)) is var (overload, projection)
                && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1) is { Value.ConstantValue: { HasValue: true, Value: int size and > 0 } } width
                && Argument(call, ordinal: 0) is { } source && IsStable(source)
                && ExplicitParent(call) is IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation projected }
                && IsOneOf(projected.TargetMethod, select)
                && projected.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1) is { } selector
                && Lambda(selector.Value) is { Symbol.Parameters: [var window], Body.Operations: [IReturnOperation { ReturnedValue: { } value }] }
                && (IsOneOf(overload, fullWindows) ? size : 1) is var guaranteed
                && value.DescendantsAndSelf().All(part => ReadsElements(part, window, guaranteed))
                && IsCopied(projected)
                    ? (NameLocation(call), call.TargetMethod.Name, $"pass the projection to the `{projection.Name}` overload that reuses one buffer",
                        [Edits.Replace(projected.Syntax, $"{source}.{projection}({(width, projection.Parameters[1])}, {(selector, projection.Parameters[2])})")])
                    : null);
    }
}
