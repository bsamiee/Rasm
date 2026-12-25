using System.Collections.Concurrent;
using System.Globalization;
using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.CompilerServices;

namespace Rasm.Imaging.Materials;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MaterialLayout {
    private static readonly ConcurrentDictionary<FieldInfo, uint> s_offsets = new();

    public static uint Size(Type record) => (uint)RuntimeHelpers.SizeOf(record.TypeHandle);

    public static Option<uint> Offset(Type record, string path)
        => path.Split('.', '[').Aggregate(Some((Type: record, At: 0u)), static (held, step) => held.Bind(at => Stepped(at.Type, step).Map(next => (next.Type, at.At + next.At))))
            .Map(static found => found.At);

    private static Option<(Type Type, uint At)> Stepped(Type type, string step)
        => type.IsDefined(typeof(InlineArrayAttribute), inherit: false) && type.GetFields() is [var element]
            ? Some((element.FieldType, uint.Parse(step.AsSpan()[..^1], CultureInfo.InvariantCulture) * Size(element.FieldType)))
            : Optional(type.GetField(step)).Map(static field => (field.FieldType, s_offsets.GetOrAdd(field, Measured)));

    private static unsafe uint Measured(FieldInfo field) {
        DynamicMethod method = new(field.Name, typeof(nint), [typeof(nint)], restrictedSkipVisibility: true);
        ILGenerator il = method.GetILGenerator();
        il.Emit(OpCodes.Ldarg_0);
        il.Emit(OpCodes.Ldflda, field);
        il.Emit(OpCodes.Conv_U);
        il.Emit(OpCodes.Ret);
        long origin = 0L;
        return (uint)(method.CreateDelegate<Func<nint, nint>>()((nint)(&origin)) - (nint)(&origin));
    }
}
