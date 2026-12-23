using System.Globalization;
using System.Numerics;
using Microsoft.CodeAnalysis;

namespace Taraz.CSharp.Numerics;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct IntegerRange(int Width, bool Signed) {
    private int ValueBits => Width - (Signed ? 1 : 0);

    internal BigInteger Minimum => Signed ? -(BigInteger.One << ValueBits) : BigInteger.Zero;

    internal BigInteger Maximum => (BigInteger.One << ValueBits) - BigInteger.One;

    internal bool Contains(BigInteger value) => value >= Minimum && value <= Maximum;

    internal int Shift(int count) => count & (Width - 1);
}

internal sealed class NumericTypes(CompilationStart host) {
    internal INamedTypeSymbol? Half { get; } = host.Type("T:System.Half");

    internal INamedTypeSymbol? Int128 { get; } = host.Type("T:System.Int128");

    internal INamedTypeSymbol? UInt128 { get; } = host.Type("T:System.UInt128");

    internal IntegerRange? Integer(ITypeSymbol? type)
        => type?.SpecialType switch {
            SpecialType.System_SByte => new(8 * sizeof(sbyte), Signed: true),
            SpecialType.System_Byte => new(8 * sizeof(byte), Signed: false),
            SpecialType.System_Int16 => new(8 * sizeof(short), Signed: true),
            SpecialType.System_UInt16 or SpecialType.System_Char => new(8 * sizeof(ushort), Signed: false),
            SpecialType.System_Int32 => new(8 * sizeof(int), Signed: true),
            SpecialType.System_UInt32 => new(8 * sizeof(uint), Signed: false),
            SpecialType.System_Int64 => new(8 * sizeof(long), Signed: true),
            SpecialType.System_UInt64 => new(8 * sizeof(ulong), Signed: false),
            (SpecialType.System_IntPtr or SpecialType.System_UIntPtr) and var native => new(
                8 * (host.Compilation.Options.Platform is Platform.X86 or Platform.Arm ? sizeof(int) : sizeof(long)),
                Signed: native is SpecialType.System_IntPtr),
            _ when IsSame(type, Int128) => new(16 * sizeof(long), Signed: true),
            _ when IsSame(type, UInt128) => new(16 * sizeof(ulong), Signed: false),
            _ => null,
        };

    internal BigInteger? IntegerConstant(IOperation? operation)
        => Integer(operation?.Type) is not null && operation?.ConstantValue is { HasValue: true, Value: IConvertible value }
            ? IntegerValue(value)
            : null;

    internal static BigInteger IntegerValue(IConvertible value)
        => value is char character ? new BigInteger(character) : new BigInteger(value.ToDecimal(CultureInfo.InvariantCulture));
}
