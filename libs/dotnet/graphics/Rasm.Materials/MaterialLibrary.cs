using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Materials.Designs;

namespace Rasm.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Stages and their listing, with the code that runs them. Every design belongs to one. This one runs on the processor of any system")]
public unsafe class MaterialLibrary : IDisposable {
    internal delegate (material_status Status, T Value) LibraryCall<T>(material_library* library, material_error** error);

    private static readonly Lazy<nint> s_table = new(static () => Matched(NativeMethods.material_interface_resolve(NativeMethods.InterfaceDigest)));

    private static readonly Lazy<Fin<MaterialLibrary>> s_default = new(static () => Open().RunSafe());

    [Description("Operations of the build it was opened from. What one build made goes to that build alone")]
    internal material_interface* Table { get; }

    internal NativeResource Native { get; }

    [Description("Records of every library that was opened, a later one taking the place of an earlier of the same name")]
    public MaterialListing Listing { get; }

    public bool IsClosed => Native.IsClosed;

    internal MaterialLibrary(material_interface* table, NativeResource native, MaterialListing listing) => (Table, Native, Listing) = (table, native, listing);

    public void Dispose() => Release();

    private protected virtual void Release() => Native.Dispose();

    // --- [OPENING]

    [Description("The one that designs read without a library belong to")]
    public static IO<MaterialLibrary> Default => IO.lift(static () => s_default.Value);

    public static IO<MaterialLibrary> Open()
        => Located(Apart(static _ => {
            material_interface* table = (material_interface*)s_table.Value;
            return Opened(table, null, null, 0, null).Map(native => new MaterialLibrary(table, native, MaterialListing.Current));
        }));

    internal static nint Matched(material_interface* table)
        => table is null ? throw new InvalidOperationException($"{nameof(material_interface)} rejected headers 0x{NativeMethods.InterfaceDigest:X16}") : (nint)table;

    internal static Fin<NativeResource> Opened(material_interface* table, void* queue, material_shaders* sources, int count, scheduling_opening* opening)
        => Answered(table, null, (_, error) => {
            material_library* made = null;
            material_status status = table->library_open(NativeMethods.InterfaceDigest, queue, sources, (nuint)count, opening, &made, error);
            return (status, (nint)made);
        }, nameof(MaterialLibrary)).Map(made => new NativeResource(made, address => table->library_destroy((material_library*)address)));

    [Description("Says that a system lacks the library in place of what its loader says")]
    internal static IO<T> Located<T>(IO<T> opened)
        => opened.MapFail(static error => error.HasException<DllNotFoundException>() || error.HasException<EntryPointNotFoundException>()
            ? Fault.Of(MaterialReason.Missing, nameof(MaterialLibrary), inner: error) : error);

    // --- [CALLS]

    internal Fin<T> Called<T>(LibraryCall<T> call, object subject) => Native.Retained(address => Answered(Table, (material_library*)address, call, subject));

    internal Fin<T> Created<T>(LibraryCall<nint> call, object subject, Func<nint, T> create) => Called(call, subject).Map(create);

    private static Fin<T> Answered<T>(material_interface* table, material_library* library, LibraryCall<T> call, object subject) {
        material_error* error = null;
        try {
            (material_status status, T value) = call(library, &error);
            return status switch {
                material_status.done => value,
                material_status.cancelled => Errors.Cancelled,
                material_status.missing => Refused(MaterialReason.Missing, subject, error),
                material_status.invalid => Refused(MaterialReason.Invalid, subject, error),
                material_status.unsupported => Refused(MaterialReason.Unsupported, subject, error),
                material_status.failed => Refused(MaterialReason.Failed, subject, error),
                material_status.out_of_memory => Refused(MaterialReason.OutOfMemory, subject, error),
                material_status.stalled => Refused(MaterialReason.Stalled, subject, error),
                material_status.interrupted => Refused(MaterialReason.Interrupted, subject, error),
            };
        } finally {
            table->error_destroy(error);
        }
    }

    private static Error Refused(MaterialReason reason, object subject, material_error* error)
        => (nint)error switch {
            0 => Fault.Of(reason, subject),
            _ => MaterialRefusal.Of(error).IfNone(() => Fault.Of(reason, Text(error->place) switch { "" => subject, var place => place }, inner: Error.New(Text(error->message)))),
        };

    [Description("Runs a call that forms or compiles on a thread of its own")]
    internal static IO<T> Apart<T>(Func<EnvIO, Fin<T>> call)
        => IO.liftAsync(env => Task.Factory.StartNew(() => call(env), CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default)).Bind(static outcome => IO.lift(outcome));

    internal static string Text(sbyte* text) => Encoding.UTF8.GetString(MemoryMarshal.CreateReadOnlySpanFromNullTerminated((byte*)text));

    // --- [MATERIALS]

    [Description("Reads the text a design is saved as, or a Weaving Information File as a cotton cloth. Its relative paths start from the origin")]
    public Fin<MaterialDesign> Design(string text, Option<string> origin = default) => MaterialDesign.Of(this, text, origin);

    // --- [USAGE]

    [Description("Longest and whole time its commands took, and the most memory its work held")]
    public IO<(NodaTime.Duration Longest, NodaTime.Duration Total, ulong PeakBytes)> Usage
        => IO.lift(() => Called((library, _) => {
            scheduling_usage usage = Table->library_usage_read(library);
            return (material_status.done, (NodaTime.Duration.FromSeconds(usage.longest), NodaTime.Duration.FromSeconds(usage.seconds), usage.peak));
        }, nameof(Usage)));
}
