using System.Diagnostics.CodeAnalysis;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

public enum LutInterpolation : uint {
    Trilinear = 0,
    Tetrahedral = 1,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed class Lut3D : IEquatable<Lut3D> {
    private readonly ImmutableArray<float> _data;

    private Lut3D(int size, ImmutableArray<float> samples, Vector3 domainMinimum, Vector3 domainMaximum) {
        (Size, _data, DomainMinimum, DomainMaximum) = (size, samples, domainMinimum, domainMaximum);
        Digest = PassDigest.Of(hash => hash.Integer(size).Vector(domainMinimum).Vector(domainMaximum).Singles(_data.AsSpan())).Value;
    }

    public int Size { get; }
    public ReadOnlySpan<float> Data => _data.AsSpan();
    public ImmutableArray<float> Samples => _data;
    public Vector3 DomainMinimum { get; }
    public Vector3 DomainMaximum { get; }
    public UInt128 Digest { get; }

    [OverloadResolutionPriority(1)]
    public static Fin<Lut3D> From(int size, ReadOnlySpan<float> samples, Vector3 domainMinimum, Vector3 domainMaximum)
        => Validated(size, samples, domainMinimum, domainMaximum) switch {
            Fin<Unit>.Fail { Error: var error } => error,
            _ => new Lut3D(size, ImmutableArray.Create(samples), domainMinimum, domainMaximum),
        };

    public static Fin<Lut3D> From(int size, ReadOnlyMemory<float> samples, Vector3 domainMinimum, Vector3 domainMaximum)
        => From(size, samples.Span, domainMinimum, domainMaximum);

    public static Fin<Lut3D> From(int size, ImmutableArray<float> samples, Vector3 domainMinimum, Vector3 domainMaximum)
        => samples.IsDefault
            ? Fault.Of(ImagingReason.Miscounted, (size, 0))
            : Validated(size, samples.AsSpan(), domainMinimum, domainMaximum).Map(_ => new Lut3D(size, samples, domainMinimum, domainMaximum));

    public Vector3 Sample(Vector3 color, LutInterpolation interpolation = LutInterpolation.Tetrahedral) {
        Vector3 span = DomainMaximum - DomainMinimum;
        Vector3 normalized = Vector3.MinNumber(Vector3.MaxNumber((color - DomainMinimum) / span, Vector3.Zero), Vector3.One) * (Size - 1);
        Vector3 anchor = Vector3.Min(Vector3.Truncate(normalized), new(Size - 2));
        Vector3 fraction = normalized - anchor;
        ReadOnlySpan<Vector3> table = MemoryMarshal.Cast<float, Vector3>(_data.AsSpan());
        int plane = Size * Size;
        int start = ((int)anchor.Z * Size + (int)anchor.Y) * Size + (int)anchor.X;
        Vector3 first = table[start];
        Vector3 last = table[start + plane + Size + 1];
        return interpolation switch {
            LutInterpolation.Trilinear => Vector3.Lerp(
                Vector3.Lerp(Vector3.Lerp(first, table[start + 1], fraction.X), Vector3.Lerp(table[start + Size], table[start + Size + 1], fraction.X), fraction.Y),
                Vector3.Lerp(Vector3.Lerp(table[start + plane], table[start + plane + 1], fraction.X), Vector3.Lerp(table[start + plane + Size], last, fraction.X), fraction.Y),
                fraction.Z),
            LutInterpolation.Tetrahedral => Tetrahedral(fraction, table[start..], first, last, Size, plane),
        };
    }

    private static Vector3 Tetrahedral(Vector3 fraction, ReadOnlySpan<Vector3> corners, Vector3 first, Vector3 last, int row, int plane) {
        float maximum = float.Max(float.Max(fraction.X, fraction.Y), fraction.Z);
        float minimum = float.Min(float.Min(fraction.X, fraction.Y), fraction.Z);
        int high = maximum == fraction.X ? 0 : maximum == fraction.Y ? 1 : 2;
        int low = minimum == fraction.Z ? 2 : minimum == fraction.Y ? 1 : 0;
        ReadOnlySpan<int> steps = [1, row, plane];
        Vector3 upper = corners[steps[high]];
        Vector3 lower = corners[1 + row + plane - steps[low]];
        return first + maximum * (upper - first) + fraction[3 - high - low] * (lower - upper) + minimum * (last - lower);
    }

    public void Evaluate(ReadOnlySpan<Vector3> input, Span<Vector3> output, LutInterpolation interpolation = LutInterpolation.Tetrahedral) {
        ArgumentOutOfRangeException.ThrowIfLessThan(output.Length, input.Length, nameof(output));
        for (int i = 0; i < input.Length; i++) output[i] = Sample(input[i], interpolation);
    }

    public void AppendDigest(XxHash128 hash) => hash.Digest(Digest);

    public bool Equals([NotNullWhen(true)] Lut3D? other)
        => other is not null && (ReferenceEquals(this, other)
            || (Digest == other.Digest && Size == other.Size && DomainMinimum == other.DomainMinimum && DomainMaximum == other.DomainMaximum
                && _data.AsSpan().SequenceEqual(other._data.AsSpan())));

    public override bool Equals([NotNullWhen(true)] object? obj) => obj is Lut3D other && Equals(other);

    public override int GetHashCode() => Digest.GetHashCode();

    public static bool operator ==(Lut3D? left, Lut3D? right) => Equals(left, right);

    public static bool operator !=(Lut3D? left, Lut3D? right) => !Equals(left, right);

    private static Fin<Unit> Validated(int size, ReadOnlySpan<float> samples, Vector3 domainMinimum, Vector3 domainMaximum)
        => size switch {
            < 2 => Fault.Of(ImagingReason.Range, size),
            _ when size > System.Array.MaxLength / 3 / size / size => Fault.Of(ImagingReason.Oversize, size),
            _ when samples.Length != 3 * size * size * size => Fault.Of(ImagingReason.Miscounted, (size, samples.Length)),
            _ => Luts.Checked(samples, domainMinimum, domainMaximum),
        };
}
