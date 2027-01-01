using Microsoft.VisualStudio.Threading;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;

namespace Rasm.Materials.Forming;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed unsafe class MaterialSession : IDisposable {
    internal delegate scheduling_status CreateCall<T>(
        material_program* program, material_instance* instance, material_domain* domain, material_environment* environment, T** made, void** error) where T : unmanaged;

    internal delegate scheduling_status DesignCall(nint address, material_program* program, material_instance* instance, material_environment* surroundings, void** error);

    internal delegate scheduling_status SessionCall(nint address, void** error);

    internal delegate (scheduling_status Status, T Value) WatchedCall<T>(nint address, uint* cancelled, double* share, void** error);

    internal delegate (scheduling_status Status, T Value) SecondCall<T>(
        nint address, material_program* second, material_instance* instance, uint* cancelled, double* share, void** error);

    private delegate T InstanceCall<T>(material_program* program, material_instance* instance, PinnedMemory pins);

    private readonly AsyncSemaphore _turn = new(1);
    private readonly CancellationTokenSource _dropping = new();
    private readonly CancellationToken _dropped;
    private readonly NativeResource _native;
    private readonly DesignCall _edit;
    private readonly Ref<Seq<SurfaceTexture>> _given;
    private long _asked;
    private int _disposed;

    private Seq<SurfaceTexture> Atlas { get; }
    internal MaterialProgram Program { get; private set; }
    internal MaterialInstance Instance { get; private set; }

    private MaterialSession(nint address, DesignCall edit, Action<nint> destroy, MaterialProgram program, MaterialDomain domain) {
        Seq<SurfaceTexture> atlas = domain is MaterialDomain.Object body ? Kept(body.Atlas.Textures) : [];
        Ref<Seq<SurfaceTexture>> given = Ref(Kept(domain.Surroundings.Textures));
        (_dropped, _edit, Atlas, _given, Program, Instance) = (_dropping.Token, edit, atlas, given, program, domain.Instance);
        _native = new NativeResource(address, made => {
            destroy(made);
            ignore((atlas + atomic(() => (Held: given.Value, Next: given.Swap(static _ => Seq<SurfaceTexture>())).Held)).Iter(static texture => texture.Dispose()));
        }, program.Native);
    }

    internal MaterialLibrary Library => Program.Library;
    internal Seq<SurfaceTexture> Textures => Atlas + atomic(() => _given.Value) + Program.Pictures.Textures;

    internal static Fin<(MaterialSession Session, float Texel)> Of<T>(MaterialProgram program, MaterialDomain domain, CreateCall<T> create, DesignCall edit, Action<nint> destroy) where T : unmanaged
        => program.Design.Bound.Bind(design => Instanced(program, design, domain.Instance, (form, instance, pins) => {
            material_domain planned = domain.Parameters(program, pins);
            return program.Library.Created<T, (MaterialSession, float)>((_, made, error) => {
                material_domain over = planned;
                material_environment around = domain.Surroundings.Parameters(program.Library, pins);
                return create(form, instance, &over, &around, made, error);
            }, domain, made => (new MaterialSession(made, edit, destroy, program, domain), planned.placement.texel));
        }));

    private static Seq<SurfaceTexture> Kept(Seq<SurfaceTexture> textures) => textures.Choose(static texture => texture.Retain()).Strict();

    private static T Instanced<T>(MaterialProgram program, MaterialDesign.Held design, MaterialInstance owner, InstanceCall<T> call)
        => design.Retained(() => program.Native.Retained(address => {
            using PinnedMemory pins = new();
            return call((material_program*)address, owner.Parameters(design, pins), pins);
        }));

    // --- [TURNS]

    internal IO<T> InTurn<T>(IO<T> body)
        => use(IO.liftAsync(env => _turn.EnterAsync(env.Token))).Bind(_ => body).Bracket();

    internal IO<Option<T>> Newest<T>(IO<T> body)
        => IO.lift(() => Interlocked.Increment(ref _asked)).Bind(asked =>
            InTurn(IO.lift(() => asked == Interlocked.Read(ref _asked)).Bind(newest => newest ? body.Map(Some) : IO.pure(Option<T>.None))));

    // --- [CALLS]

    internal T Read<T>(Func<nint, T> read) => _native.Retained(read);

    internal Fin<Unit> Called(SessionCall call, object subject, Func<Unit> done)
        => _native.Retained(address => Library.Called((_, error) => (call(address, error), unit), subject).Map(_ => done()));

    internal IO<T> Watched<T>(WatchedCall<T> call, object subject, Option<IProgress<double>> progress = default, Seq<SurfaceTexture> targets = default)
        => MaterialLibrary.Apart(env => {
            using CancellationTokenSource either = CancellationTokenSource.CreateLinkedTokenSource(env.Token, _dropped);
            return NativeCall.Watched(progress.ValueUnsafe(), (cancelled, share) => _native.Retained(address =>
                Library.Called((_, error) => call(address, cancelled, share, error), subject).MapFail(error => {
                    if (error.HasReason(MaterialReason.Stalled))
                        ignore((Textures + targets).Distinct().Iter(static texture => ignore(texture.Detached())));
                    return error;
                })), either.Token);
        });

    internal IO<T> Beside<T>(MaterialDesign other, SecondCall<T> call, Seq<SurfaceTexture> targets)
        => (from second in use(IO.lift(() => Program).Bind(shown => shown.With(other)))
            from design in IO.lift(second.Design.Bound)
            from value in Watched((address, cancelled, share, error) => Instanced(second, design, Instance, (program, instance, _) =>
                call(address, program, instance, cancelled, share, error)), nameof(MaterialDesign), None, targets + second.Pictures.Textures)
            select value).Bracket();

    // --- [EDITING]

    internal IO<Unit> Edited(MaterialDesign design, Option<MaterialSurroundings> surroundings, Option<MaterialInstance> instance, Func<Unit>? changed = null) {
        Fin<Unit> Apply(MaterialProgram next, MaterialInstance selected)
            => next.Design.Bound.Bind(held => Instanced(next, held, selected, (program, owner, pins) => {
                material_environment* around = pins.Of(surroundings.Map(stated => stated.Parameters(Library, pins)).ToNullable());
                return Called((address, error) => _edit(address, program, owner, around, error), nameof(MaterialDesign), () => {
                    Replaced(next, selected, surroundings);
                    return changed?.Invoke() ?? unit;
                });
            }));

        return IO.lift(() => (Same: Program.Shows(design), Owner: instance.IfNone(Instance))).Bind(state =>
            state.Same && state.Owner == Instance && surroundings.IsNone ? unitIO
                : (state.Same ? IO.pure(Program) : use(Program.With(design))).Bind(next => IO.lift(() => Apply(next, state.Owner))).Bracket());
    }

    private void Replaced(MaterialProgram next, MaterialInstance owner, Option<MaterialSurroundings> surroundings) {
        ignore(surroundings.Iter(stated => {
            Seq<SurfaceTexture> after = Kept(stated.Textures);
            Seq<SurfaceTexture> before = atomic(() => (Held: _given.Value, Next: _given.Swap(_ => after)).Held);
            ignore(before.Iter(static texture => texture.Dispose()));
        }));
        if (!ReferenceEquals(next, Program))
            _native.Follow(next.Native);

        (Program, Instance) = (next, owner);
    }

    // --- [CLEANUP]

    public void Dispose() {
        if (Interlocked.Exchange(ref _disposed, 1) is not 0)
            return;
        _dropping.Cancel();
        _native.Dispose();
        _turn.Dispose();
        _dropping.Dispose();
    }
}
