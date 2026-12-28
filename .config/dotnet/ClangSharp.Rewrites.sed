/^ *\[DllImport\(/,/;$/s/^( *)public static extern /\1internal static extern /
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
s/^\[AttributeUsage\(AttributeTargets\.Struct \|/& AttributeTargets.Method |/
/new [A-Za-z0-9_.]*Vector([234]|64<[a-z]+>|128<[a-z]+>)$/ {
:row
N
/\n *\}[^\n]*$/!b row
s/new ([A-Za-z0-9_.]*Vector(64|128))<[a-z]+>\n *\{/\1.Create(/
s/new ([A-Za-z0-9_.]*Vector[234])\n *\{/new \1(/
s/\n *[xyzwXYZW] = ([^,]*),/ \1,/g
s/,\n *\}/)/
s/(Vector128\.Create\([^,]*,[^,]*,[^,)]*)\)/\1, 0F)/
}
s/^( *[A-Za-z0-9_.]+ [a-z0-9_]+ = )&([a-z0-9_]+->[a-z0-9_]+\[)/\1\2/
