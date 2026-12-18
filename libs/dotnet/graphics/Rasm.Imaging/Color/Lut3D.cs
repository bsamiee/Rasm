using System.Diagnostics.CodeAnalysis;
using System.IO.Hashing;
using System.Numerics;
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

    public static Fin<Lut3D> From(int size, ReadOnlySpan<float> samples, Vector3 domainMinimum, Vector3 domainMaximum)
        => Validated(size, samples, domainMinimum, domainMaximum).Map(_ => new Lut3D(size, ImmutableArray.Create(samples), domainMinimum, domainMaximum));

    public static Fin<Lut3D> From(int size, ReadOnlyMemory<float> samples, Vector3 domainMinimum, Vector3 domainMaximum)
        => From(size, samples.Span, domainMinimum, domainMaximum);

    public static Fin<Lut3D> From(int size, ImmutableArray<float> samples, Vector3 domainMinimum, Vector3 domainMaximum)
        => samples.IsDefault
            ? Fault.Of(ImagingReason.Miscounted, (size, 0))
            : Validated(size, samples.AsSpan(), domainMinimum, domainMaximum).Map(_ => new Lut3D(size, samples, domainMinimum, domainMaximum));

    public Vector3 Sample(Vector3 color, LutInterpolation interpolation = LutInterpolation.Tetrahedral) {
        Vector3 span = DomainMaximum - DomainMinimum;
        Vector3 normalized = Vector3.Clamp((color - DomainMinimum) / span, Vector3.Zero, Vector3.One) * (Size - 1);
        int last = Size - 2;
        int r0 = int.Clamp((int)normalized.X, 0, last);
        int g0 = int.Clamp((int)normalized.Y, 0, last);
        int b0 = int.Clamp((int)normalized.Z, 0, last);
        (float fr, float fg, float fb) = (normalized.X - r0, normalized.Y - g0, normalized.Z - b0);
        ReadOnlySpan<Vector3> table = MemoryMarshal.Cast<float, Vector3>(_data.AsSpan());
        int plane = Size * Size;
        int o000 = b0 * plane + g0 * Size + r0;
        Vector3 c000 = table[o000];
        Vector3 c111 = table[o000 + plane + Size + 1];
        return interpolation switch {
            LutInterpolation.Trilinear => Vector3.Lerp(
                Vector3.Lerp(Vector3.Lerp(c000, table[o000 + 1], fr), Vector3.Lerp(table[o000 + Size], table[o000 + Size + 1], fr), fg),
                Vector3.Lerp(Vector3.Lerp(table[o000 + plane], table[o000 + plane + 1], fr), Vector3.Lerp(table[o000 + plane + Size], c111, fr), fg),
                fb),
            LutInterpolation.Tetrahedral => (fr >= fg, fg >= fb, fr >= fb) switch {
                (true, true, _) => c000 + fr * (table[o000 + 1] - c000) + fg * (table[o000 + Size + 1] - table[o000 + 1]) + fb * (c111 - table[o000 + Size + 1]),
                (true, false, true) => c000 + fr * (table[o000 + 1] - c000) + fb * (table[o000 + plane + 1] - table[o000 + 1]) + fg * (c111 - table[o000 + plane + 1]),
                (true, false, false) => c000 + fb * (table[o000 + plane] - c000) + fr * (table[o000 + plane + 1] - table[o000 + plane]) + fg * (c111 - table[o000 + plane + 1]),
                (false, false, _) => c000 + fb * (table[o000 + plane] - c000) + fg * (table[o000 + plane + Size] - table[o000 + plane]) + fr * (c111 - table[o000 + plane + Size]),
                (false, true, false) => c000 + fg * (table[o000 + Size] - c000) + fb * (table[o000 + plane + Size] - table[o000 + Size]) + fr * (c111 - table[o000 + plane + Size]),
                (false, true, true) => c000 + fg * (table[o000 + Size] - c000) + fr * (table[o000 + Size + 1] - table[o000 + Size]) + fb * (c111 - table[o000 + Size + 1]),
            },
        };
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

    public override bool Equals(object? obj) => obj is Lut3D other && Equals(other);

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
