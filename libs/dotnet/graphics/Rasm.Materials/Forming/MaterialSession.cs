using System.ComponentModel;
using LanguageExt.UnsafeValueAccess;
using Microsoft.VisualStudio.Threading;
using Rasm.ClangSharp;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;

namespace Rasm.Materials.Forming;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What a raster and a sampler share: turns, edits, cancelling, and a share of every texture they were planned from")]
internal sealed unsafe class MaterialSession : IDisposable {
    internal delegate (material_status Status, nint Made) CreateCall(
        material_program* program, material_instance* instance, material_domain* domain, material_environment* environment, material_error** error);

    internal delegate material_status DesignCall(nint address, material_program* program, material_instance* instance, material_error** error);

    internal delegate material_status SessionCall(nint address, material_error** error);

    internal delegate (material_status Status, T Value) WatchedCall<T>(nint address, uint* cancelled, double* share, material_error** error);

    internal delegate (material_status Status, T Value) SecondCall<T>(
        nint address, material_program* second, material_instance* instance, uint* cancelled, double* share, material_error** error);

    private delegate T InstanceCall<T>(material_program* program, material_instance* instance);

    private readonly AsyncSemaphore _turn = new(1);
    private readonly CancellationTokenSource _dropping = new();
    private readonly CancellationToken _dropped;
    private readonly NativeResource _native;
    private readonly Atom<Seq<SurfaceTexture>> _given;
    private long _asked;

    internal MaterialProgram Program { get; private set; }
    internal MaterialInstance Instance { get; private set; }
    internal MaterialLibrary Library => Program.Library;

    private MaterialSession(nint address, Action<nint> destroy, MaterialProgram program, MaterialDomain domain) {
        Atom<Seq<SurfaceTexture>> given = Atom(Kept(domain.Textures));
        (_dropped, _given, Program, Instance) = (_dropping.Token, given, program, domain.Instance);
        _native = new NativeResource(address, made => {
            destroy(made);
            ignore(given.Value.Iter(static texture => texture.Dispose()));
        }, program.Native);
    }

    [Description("Plans a domain and forms nothing yet, and answers the domain as it was planned")]
    internal static Fin<(MaterialSession Session, material_domain Domain)> Of(MaterialProgram program, MaterialDomain domain, CreateCall create, Action<nint> destroy) {
        using PinnedMemory pins = new();
        material_domain planned = domain.Parameters(program, pins);
        material_environment around = domain.Surroundings.Parameters(program.Library, pins);
        return program.Design.Bound.Bind(design => Instanced(program, design, domain.Instance, (form, instance) => program.Library.Created((_, error) => {
            (material_domain over, material_environment beside) = (planned, around);
            return create(form, instance, &over, &beside, error);
        }, domain, made => (new MaterialSession(made, destroy, program, domain), planned))));
    }

    private static Seq<SurfaceTexture> Kept(Seq<SurfaceTexture> textures) => textures.Choose(static texture => texture.Retain()).Strict();

    private static T Instanced<T>(MaterialProgram program, MaterialDesign.Held design, MaterialInstance owner, InstanceCall<T> call)
        => design.Retained(() => program.Native.Retained(address => {
            using PinnedMemory pins = new();
            return call((material_program*)address, owner.Parameters(design, pins));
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
        WatchedCall<T> call, object subject, Option<IProgress<double>> progress = default, Seq<SurfaceTexture> targets = default, Option<MaterialProgram> second = default)
        => MaterialLibrary.Apart(env => {
            using CancellationTokenSource either = CancellationTokenSource.CreateLinkedTokenSource(env.Token, _dropped);
            return NativeCall.Watched(progress.ValueUnsafe(), (cancelled, share) =>
                _native.Retained(address => Library.Called((_, error) => call(address, cancelled, share, error), subject)), either.Token);
        }).Catch(static error => error.HasReason(MaterialReason.Stalled), error => IO.lift(() =>
            (Program.Cons(second.ToSeq()).Iter(static held => held.Pictures.Detached()), targets.Iter(static texture => ignore(texture.Detached())))).Bind(_ => IO.fail<T>(error)));

    [Description("Compiles another design for one call beside the one that is formed, which stays")]
    internal IO<T> Beside<T>(MaterialDesign other, SecondCall<T> call, Seq<SurfaceTexture> targets)
        => (from second in use(IO.lift(() => Program).Bind(shown => shown.With(other)))
            from design in IO.lift(second.Design.Bound)
            from value in Watched((address, cancelled, share, error) => Instanced(second, design, Instance, (program, instance) =>
                call(address, program, instance, cancelled, share, error)), nameof(MaterialDesign), None, targets, second)
            select value).Bracket();

    // --- [EDITING]

    [Description("Goes on with another design, with other things of the surface's own or with other surroundings, and says whether that changed anything")]
    internal IO<bool> Edited(MaterialDesign design, Option<MaterialInstance> instance, DesignCall edit, Option<MaterialSurroundings> surroundings = default)
        => IO.lift(() => (Program, Owner: instance.IfNone(Instance))).Bind(shown =>
            surroundings.IsNone && shown.Owner == Instance && shown.Program.Shows(design) ? IO.pure(value: false) : Taken(shown.Program, design, shown.Owner, edit, surroundings));

    private IO<bool> Taken(MaterialProgram shown, MaterialDesign design, MaterialInstance owner, DesignCall edit, Option<MaterialSurroundings> surroundings)
        => (from next in use(shown.With(design))
            from taken in IO.lift(() => next.Design.Bound.Bind(held => Instanced(next, held, owner, (program, instance) =>
                Called((address, error) => edit(address, program, instance, error), nameof(MaterialDesign)))))
            from replaced in IO.lift(() => Replaced(next, owner, surroundings))
            select true).BracketFail();

    private Unit Replaced(MaterialProgram next, MaterialInstance owner, Option<MaterialSurroundings> surroundings) {
        ignore(surroundings.Iter(stated => {
            (Seq<SurfaceTexture> before, Seq<SurfaceTexture> after) = (_given.Value, Kept(stated.Textures));
            _ = _given.Swap(_ => after);
            ignore(before.Iter(static texture => texture.Dispose()));
        }));
        _native.Follow(next.Native);
        next.Dispose();
        return ignore((Program, Instance) = (next, owner));
    }
}
