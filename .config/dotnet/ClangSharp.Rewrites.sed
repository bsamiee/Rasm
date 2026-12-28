1s/^/#pragma warning disable CS1718\
/
/^ *\[DllImport\(/,/;$/s/^( *)public static extern /\1internal static extern /
s/^( *(public|internal) static )(partial class )/\1unsafe \3/
s/^( *(public|internal) const )uint ([A-Za-z0-9_]+ = [0-9]{1,9};)$/\1int \3/
s/ \? 1 : 0 \? / ? /g
/partial struct _[A-Za-z0-9_]+_e__FixedBuffer$/ {
N
N
s/struct ([A-Za-z0-9_]+)\n *\{\n *public ([A-Za-z0-9_.]+) e0;/&\
        public static implicit operator \1(\2[] rows) { \1 held = default; rows.CopyTo((System.Span<\2>)held); return held; }\
        [System.Diagnostics.CodeAnalysis.UnscopedRef] private readonly System.ReadOnlySpan<byte> Bytes => System.Runtime.InteropServices.MemoryMarshal.AsBytes((System.ReadOnlySpan<\2>)this);\
        public readonly override bool Equals(object other) => other is \1 held \&\& System.MemoryExtensions.SequenceEqual(Bytes, held.Bytes);\
        public readonly override int GetHashCode() { System.HashCode hash = default; hash.AddBytes(Bytes); return hash.ToHashCode(); }/
}
/^\/\/\/ <summary>Defines the annotation found/,/^}/d
s/\[(NativeAnnotation\("([^"\\]|\\.)*"|System\.ComponentModel\.Description\("[a-z_]*")\)\] ?//g
/^ +$/d
/new System\.Numerics\.Matrix4x4$/ {
:matrix
N
/(\n *\},){2}\n *\}[^\n]*$/!b matrix
s/new System\.Numerics\.Matrix4x4\n *\{\n *(GetRow|rows) = new System\.Numerics\.Vector4\[4\]\n *\{/System.Numerics.Matrix4x4.Create(/
s/(\n *\},)\n *\},(\n *\}[^\n]*)$/\1\2/
s/new System\.Numerics\.Vector4\n *\{/new System.Numerics.Vector4(/g
s/\n *[xyzwXYZW] = ([^,]*),/ \1,/g
s/,\n *\}/)/g
}
/new [A-Za-z0-9_.]*Vector([234]|64<[a-z]+>|128<[a-z]+>)$/ {
:row
N
/\n *\}[^\n]*$/!b row
s/new ([A-Za-z0-9_.]*Vector(64|128))<[a-z]+>\n *\{/\1.Create(/
s/new ([A-Za-z0-9_.]*Vector[234])\n *\{/new \1(/
/Vector128\.Create\(/{ /\n *([wW]|GetElement\(3\)) = /!s/,(\n *\})/, 0F,\1/; }
s/\n *([xyzwXYZW]|GetElement\([0-3]\)) = ([^,]*),/ \2,/g
s/,\n *\}/)/
}
s/(^ +|\.|->)(as|base|checked|decimal|event|explicit|fixed|implicit|in|interface|internal|is|lock|object|operator|out|override|params|readonly|ref|string)([^A-Za-z0-9_ (]| [^A-Za-z0-9_ (@"[]|$)/\1@\2\3/g
s/^( +)([A-Za-z0-9_.]+)\[\] (@?[A-Za-z0-9_]+ = )new (\2\[[0-9]+\])$/\1\2* \3stackalloc \4/
s/\) \? 1 : 0 \? /) ? /g
s/(\([^()]* ([<>]|[<>=!]=) [^()]*\)) == 0/!\1/g
/^ *[A-Za-z0-9_.]+\*+ @?[A-Za-z0-9_]+ = &/!s/&(([A-Za-z0-9_@]+(->|\.))+[A-Za-z0-9_@]+\[)/\1/g
s/((->|\.)[A-Za-z0-9_@]+\[)([^][]*[A-Za-z_][^][]*)\]/\1(int)(\3)]/g
s/\.GetRow\[([^]]*)\]/.GetRow(\1)/g
s/^( +)([A-Za-z0-9_.@>-]+)\.GetElement\(([0-3])\) = (.*);$/\1\2 = \2.WithElement(\3, \4);/
s/\.GetElement\(([0-3])\)/[\1]/g
s/(float\.PositiveInfinity|__builtin_inff)\(\)/float.PositiveInfinity/g
s/float\.LogP1\(/(float)MathNet.Numerics.SpecialFunctions.Log1p(/g
s/float\.ExpM1\(/(float)MathNet.Numerics.SpecialFunctions.Expm1(/g
s/__builtin_strlen\((\w+)\)/System.Runtime.InteropServices.MemoryMarshal.CreateReadOnlySpanFromNullTerminated((byte*)\1).Length/g
s/ \? (\w+) : \(uint\)\((\w+\.\w+)\),$/ ? \1 : \2,/
:hexadecimal
s/(0x[0-9A-Fa-f]+)\.([0-9A-Fa-f])([0-9A-Fa-f]*p[-+0-9 ]+)F/\1\2.\3 - 4F/
t hexadecimal
s/(0x[0-9A-Fa-f]+)\.?p([-+0-9 ]+)F/float.ScaleB(\1, \2)/g
