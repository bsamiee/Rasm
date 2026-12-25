using System.Collections.Concurrent;
using System.Globalization;
using System.Reflection;
using System.Reflection.Emit;
using System.Resources;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.Marshalling;
using Metal;
using Microsoft.Win32.SafeHandles;
using Rasm.Imaging;
using Rasm.Imaging.Materials;

namespace Rasm.Metal.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class MaterialLibrary : SafeHandleZeroOrMinusOneIsInvalid {
    internal delegate material_status NativeCall(material_error** error);

    private readonly FrozenDictionary<string, material_stage> _stages;
    private readonly ConcurrentDictionary<Type, Fin<FrozenDictionary<uint, material_parameter>>> _layouts = new();

    internal Lock Gate { get; } = new();

    private MaterialLibrary(material_library* library) : base(ownsHandle: true) {
        SetHandle((nint)library);
        material_stage* stages = null;
        nuint count = NativeMethods.material_library_stages_read(library, &stages);
        _stages = new ReadOnlySpan<material_stage>(stages, (int)count).ToArray().ToFrozenDictionary(static stage => Text(stage.name), StringComparer.Ordinal);
    }

    // --- [OPENING]

    public static Fin<MaterialLibrary> Open(IMTLDevice device, Option<string> archive = default, params ReadOnlySpan<string> shaderLibraries) {
        string[] paths = shaderLibraries.ToArray();
        return Try.lift(() => Opened(device, archive, paths)).Run()
            .MapFail(static error => error.HasException<DllNotFoundException>() ? Fault.Of(MetalReason.Missing, typeof(NativeMethods), inner: error) : error);
    }

    private static Fin<MaterialLibrary> Opened(IMTLDevice device, Option<string> archive, ReadOnlySpan<string> paths) {
        using UnmanagedMemoryStream shaders = Embedded();
        sbyte* kept = (sbyte*)archive.Map(static path => (nint)Utf8StringMarshaller.ConvertToUnmanaged(path)).IfNone(0);
        Span<material_shaders> sources = stackalloc material_shaders[paths.Length + 1];
        try {
            for (int i = 0; i < paths.Length; i++)
                sources[i + 1].path = (sbyte*)Utf8StringMarshaller.ConvertToUnmanaged(paths[i]);
            fixed (byte* listing = MaterialListing.Source.Span)
            fixed (material_shaders* first = sources) {
                first->bytes = shaders.PositionPointer;
                first->size = (nuint)shaders.Length;
                first->listing = (sbyte*)listing;
                first->listing_size = (nuint)MaterialListing.Source.Length;
                material_library* made = null;
                material_library** opened = &made;
                material_shaders* held = first;
                nuint count = (nuint)sources.Length;
                return Called(error => NativeMethods.material_library_open(NativeMethods.InterfaceDigest, (void*)(nint)device.Handle, held, count, kept, opened, error), device.Name)
                    .Map(_ => new MaterialLibrary(*opened));
            }
        } finally {
            Utf8StringMarshaller.Free((byte*)kept);
            foreach (material_shaders source in sources)
                Utf8StringMarshaller.Free((byte*)source.path);
        }
    }

    private static UnmanagedMemoryStream Embedded() {
        string name = $"{typeof(MaterialLibrary).Assembly.GetName().Name}.metallib";
        return typeof(MaterialLibrary).Assembly.GetManifestResourceStream(name) as UnmanagedMemoryStream ?? throw new MissingManifestResourceException(name);
    }

    protected override bool ReleaseHandle() {
        NativeMethods.material_library_destroy((material_library*)handle);
        return true;
    }

    // --- [STATUS]

    internal static Fin<Unit> Called(NativeCall call, object subject) {
        material_error* error = null;
        try {
            return call(&error) switch {
                material_status.done => unit,
                material_status.missing => Fault.Of(MetalReason.Missing, subject, inner: Cause(error)),
                material_status.invalid or material_status.unsupported => Fault.Of(MetalReason.Refused, subject, inner: Cause(error)),
                material_status.failed => Fault.Of(MetalReason.Failed, subject, inner: Cause(error)),
                material_status.out_of_memory => Fault.Of(MetalReason.OutOfMemory, subject, inner: Cause(error)),
                material_status.stalled => Fault.Of(MetalReason.Stalled, subject, inner: Cause(error)),
            };
        } finally {
            NativeMethods.material_error_destroy(error);
        }
    }

    private static Option<Error> Cause(material_error* error) => error is null ? None : Some(Error.New(Text(NativeMethods.material_error_message_read(error))));

    private static string Text(sbyte* text) => Marshal.PtrToStringUTF8((nint)text) ?? "";

    // --- [LAYOUT]

    internal Fin<FrozenDictionary<uint, material_parameter>> Layout(Type stage) => _layouts.GetOrAdd(stage, Agreed);

    private Fin<FrozenDictionary<uint, material_parameter>> Agreed(Type stage)
        => from shader in _stages.TryGetValue(stage.Name, out material_stage held) ? Fin.Succ(held) : Fault.Of(MetalReason.Missing, stage)
           let parameters = new ReadOnlySpan<material_parameter>(shader.parameters, (int)shader.parameter_count).ToArray()
           from agreed in toSeq(parameters).Find(parameter => StageLayout.Offset(stage, Text(parameter.path)) != parameter.offset).Match(
               None: () => Fault.Unless(StageLayout.Size(stage) == shader.size, MetalReason.Mismatch, (stage, shader.size)),
               Some: parameter => Fault.Of(MetalReason.Mismatch, (stage, Text(parameter.path), parameter.offset)))
           select parameters.ToFrozenDictionary(static parameter => parameter.offset);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class StageLayout {
    internal static uint Size(Type stage) => Measured(stage, il => il.Emit(OpCodes.Sizeof, stage));

    internal static uint Offset(Type stage, string path)
        => Measured(stage, il => {
            LocalBuilder record = il.DeclareLocal(stage);
            il.Emit(OpCodes.Ldloca, record);
            _ = path.Split('.', '[').Aggregate(stage, (type, step) => Stepped(il, type, step));
            il.Emit(OpCodes.Ldloca, record);
            il.Emit(OpCodes.Sub);
        });

    private static uint Measured(Type stage, Action<ILGenerator> measure) {
        DynamicMethod method = new(stage.Name, typeof(uint), [], restrictedSkipVisibility: true);
        ILGenerator il = method.GetILGenerator();
        measure(il);
        il.Emit(OpCodes.Conv_U4);
        il.Emit(OpCodes.Ret);
        return method.CreateDelegate<Func<uint>>()();
    }

    private static Type Stepped(ILGenerator il, Type type, string step) {
        FieldInfo field = type.IsDefined(typeof(InlineArrayAttribute)) ? type.GetFields()[0]
            : type.GetField(step) ?? throw new MissingFieldException(type.Name, step);
        il.Emit(OpCodes.Ldflda, field);
        if (step.EndsWith(']')) {
            il.Emit(OpCodes.Sizeof, field.FieldType);
            il.Emit(OpCodes.Ldc_I4, int.Parse(step.AsSpan()[..^1], CultureInfo.InvariantCulture));
            il.Emit(OpCodes.Mul);
            il.Emit(OpCodes.Add);
        }
        return field.FieldType;
    }
}
