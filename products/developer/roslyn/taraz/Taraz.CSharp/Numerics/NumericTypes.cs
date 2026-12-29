using System.Collections.Immutable;
using System.Globalization;
using System.Numerics;
using Microsoft.CodeAnalysis;

namespace Taraz.CSharp.Numerics;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct IntegerRange(int Bytes, bool Signed) {
    internal int Width => Bytes * 8;

    private int ValueBits => Width - (Signed ? 1 : 0);

    internal BigInteger Minimum => Signed ? -(BigInteger.One << ValueBits) : BigInteger.Zero;

    internal BigInteger Maximum => (BigInteger.One << ValueBits) - BigInteger.One;

    internal bool Contains(BigInteger value) => value >= Minimum && value <= Maximum;

    internal bool Contains(IntegerRange other) => (!other.Signed || Signed) && ValueBits >= other.ValueBits;

    internal int Shift(int count) => count & (Width - 1);
}

internal sealed class NumericTypes(CompilationStart host, INamedTypeSymbol? half, INamedTypeSymbol? wide, INamedTypeSymbol? unsignedWide) {
    private readonly ImmutableArray<INamedTypeSymbol> _integerMath = [
        .. new[] {
            typeof(Math), typeof(sbyte), typeof(byte), typeof(short), typeof(ushort), typeof(int), typeof(uint), typeof(long), typeof(ulong), typeof(nint), typeof(nuint),
        }.Select(host.Type).Append(wide).Append(unsignedWide).OfType<INamedTypeSymbol>(),
    ];

    internal static NumericTypes For(CompilationStart host)
        => host.Table(static start => new NumericTypes(start, start.Type("T:System.Half"), start.Type("T:System.Int128"), start.Type("T:System.UInt128")));

    internal INamedTypeSymbol? Half { get; } = half;

    internal INamedTypeSymbol? Int128 { get; } = wide;

    internal ImmutableArray<INamedTypeSymbol> FloatingPoint { get; } = [
        .. new[] { host.Compilation.GetSpecialType(SpecialType.System_Double), host.Compilation.GetSpecialType(SpecialType.System_Single), half }.OfType<INamedTypeSymbol>(),
    ];

    internal ImmutableArray<IMethodSymbol> IntegerMethods(string name) => [.. _integerMath.SelectMany(type => GetMethods(type, name))];

    internal IntegerRange? Integer(ITypeSymbol? type)
        => type?.SpecialType switch {
            (SpecialType.System_SByte or SpecialType.System_Byte) and var octet => new(sizeof(byte), Signed: octet is SpecialType.System_SByte),
            (SpecialType.System_Int16 or SpecialType.System_UInt16 or SpecialType.System_Char) and var word => new(sizeof(short), Signed: word is SpecialType.System_Int16),
            (SpecialType.System_Int32 or SpecialType.System_UInt32) and var integer => new(sizeof(int), Signed: integer is SpecialType.System_Int32),
            (SpecialType.System_Int64 or SpecialType.System_UInt64) and var longInteger => new(sizeof(long), Signed: longInteger is SpecialType.System_Int64),
            (SpecialType.System_IntPtr or SpecialType.System_UIntPtr) and var native => new(
                host.Compilation.Options.Platform is Platform.X86 or Platform.Arm ? sizeof(int) : sizeof(long),
                Signed: native is SpecialType.System_IntPtr),
            _ when IsSame(type, Int128) || IsSame(type, unsignedWide) => new(2 * sizeof(long), Signed: IsSame(type, Int128)),
            _ => null,
        };

    internal BigInteger? IntegerConstant(IOperation? operation)
        => Integer(operation?.Type) is not null && operation?.ConstantValue is { HasValue: true, Value: IConvertible value }
            ? IntegerValue(value)
            : null;

    internal static BigInteger IntegerValue(IConvertible value)
        => value is char character ? new BigInteger(character) : new BigInteger(value.ToDecimal(CultureInfo.InvariantCulture));
}
