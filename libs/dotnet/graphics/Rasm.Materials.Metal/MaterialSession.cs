using System.ComponentModel;
using LanguageExt.UnsafeValueAccess;
using Microsoft.VisualStudio.Threading;
using Rasm.ClangSharp;
using Rasm.Metal;
using Rasm.Metal.Textures;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed unsafe class MaterialSession : IDisposable {
    internal delegate (material_status Status, nint Made) CreateCall(material_program* program, material_instance* instance, material_error** error);

    internal delegate material_status DesignCall(nint address, material_program* program, material_instance* instance, material_error** error);

    internal delegate material_status SessionCall(nint address, material_error** error);

    internal delegate (material_status Status, T Value) WatchedCall<T>(nint address, uint* cancelled, double* share, material_error** error);

    private delegate T InstanceCall<T>(material_program* program, material_instance* instance);

    private readonly AsyncSemaphore _turn = new(1);
    private readonly CancellationTokenSource _dropping = new();
    private readonly CancellationToken _dropped;
    private readonly NativeResource _native;
    private readonly MaterialDomain _domain;
    private long _edition;
    private long _asked;

    internal MaterialProgram Program { get; private set; }
    internal MaterialLibrary Library => Program.Library;
    internal long Edition => Interlocked.Read(ref _edition);

    private MaterialSession(nint address, Action<nint> destroy, MaterialProgram program, MaterialDomain domain) {
        _dropped = _dropping.Token;
        _native = new NativeResource(address, destroy, program.Native);
        (Program, _domain) = (program, domain);
    }

    internal static Fin<MaterialSession> Of(MaterialProgram program, MaterialDomain domain, CreateCall create, Action<nint> destroy)
        => program.Design.Bound.Bind(design => Instanced(program, design, domain, (form, instance) =>
            program.Library.Created((_, error) => create(form, instance, error), domain, made => new MaterialSession(made, destroy, program, domain))));

    private static T Instanced<T>(MaterialProgram program, MaterialDesign.Held design, MaterialDomain domain, InstanceCall<T> call)
        => design.Retained(() => program.Native.Retained(address => {
            using PinnedMemory pins = new();
            return call((material_program*)address, domain.Instance.Parameters(design, pins));
        }));

    public void Dispose() {
        _dropping.Cancel();
        _dropping.Dispose();
        _turn.Dispose();
        _native.Dispose();
    }

    // --- [TURNS]

    internal IO<T> InTurn<T>(IO<T> body)
        => (from turn in use(IO.liftAsync(env => _turn.EnterAsync(env.Token)))
            from value in body
            select value).Bracket();

    internal IO<Option<T>> Newest<T>(IO<T> body)
        => from asked in IO.lift(() => Interlocked.Increment(ref _asked))
           from value in InTurn(IO.lift(() => asked == Interlocked.Read(ref _asked)).Bind(newest => newest ? body.Map(Some) : IO.pure(Option<T>.None)))
           select value;

    // --- [CALLS]

    internal T Read<T>(Func<nint, T> read) => _native.Retained(read);

    internal Fin<Unit> Called(SessionCall call, object subject) => _native.Retained(address => Library.Called((_, error) => (call(address, error), unit), subject));

    internal IO<T> Watched<T>(
        WatchedCall<T> call, object subject, Option<IProgress<double>> progress = default, Seq<TextureLease> targets = default)
        => MaterialLibrary.Apart(env => {
            using CancellationTokenSource either = CancellationTokenSource.CreateLinkedTokenSource(env.Token, _dropped);
            return NativeCall.Watched(either.Token, progress.ValueUnsafe(), (cancelled, share) =>
                _native.Retained(address => Library.Called((_, error) => call(address, cancelled, share, error), subject)));
        }).Catch(static error => error.HasReason(MetalReason.Stalled), error => IO.lift(() =>
            (Program.Pictures.Detached(), targets.Iter(static lease => ignore(lease.Detached())))).Bind(_ => IO.fail<T>(error)));

    // --- [EDITING]

    [Description("Goes on with another design, and says whether that changed anything")]
    internal IO<bool> Edited(MaterialDesign design, DesignCall edit, bool always = false)
        => IO.lift(() => Program).Bind(shown => !always && shown.Shows(design) ? IO.pure(false) : Taken(shown, design, edit));

    private IO<bool> Taken(MaterialProgram shown, MaterialDesign design, DesignCall edit)
        => (from next in use(shown.With(design))
            from taken in IO.lift(() => design.Bound.Bind(held => Instanced(next, held, _domain, (program, instance) =>
                Called((address, error) => edit(address, program, instance, error), nameof(MaterialDesign)))))
            from replaced in IO.lift(() => Replaced(next))
            select true).BracketFail();

    private Unit Replaced(MaterialProgram next) {
        _native.Follow(next.Native);
        next.Dispose();
        Program = next;
        return ignore(Interlocked.Increment(ref _edition));
    }
}
