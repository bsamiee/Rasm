using System.ComponentModel;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pictures;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Metal.Commands;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PlannedRun {
    [Description("Settings of a plan, held in place with all they point to until the plan has read them")]
    internal static unsafe Func<(nint Address, IDisposable Owner)> Pinned<T>(Func<PinnedMemory, T> record) where T : unmanaged
        => () => {
            PinnedMemory pins = new();
            return ((nint)pins.Of<T>(new[] { record(pins) }), pins);
        };

    extension(CommandScope scope) {
        [Description("Records a plan of any library between the pictures it reads and those that read it")]
        internal IO<Made> Planned(Node node, KernelPlan plan, Seq<KernelOutput> outputs)
            => (outputs, plan.Writes) is ([KernelOutput.Picture { Channels: 4 } only], [var role])
                ? scope.Produced(node, only.Extent.IfNone(plan.Size), destination => scope.Issued(plan, [new(role, Some<IMTLResource>(destination.Texture), Filled: false)]).Map(static _ => unit)).Map(static image => new Made(image))
                : from stated in IO.lift(Fault.Unless(outputs.Count == plan.Writes.Count, ImagingReason.Mismatch, (outputs.Count, plan.Writes.Count)))
                  from leased in outputs.MapM(output => output is KernelOutput.Picture { Extent: var extent, Channels: var channels }
                      ? extent.Traverse(size => IO.lift(() => scope.Renderer.Textures.Leased(size, channels, TargetKind.Written).Map(scope.Stream.Resources.Hold))).As()
                      : IO.pure(Option<TextureLease>.None))
                  from written in plan.Writes.Zip(outputs).Zip(leased, static (row, lease) => (Role: row.First, Output: row.Second, Lease: lease)).Strict().MapM(row =>
                      (row.Output is KernelOutput.Updated { Prior: var prior }
                          ? scope.Standing(row.Role, new PlannedSource(prior), filled: false)
                          : IO.pure(new PlannedResource(row.Role, row.Lease.Map(static lease => (IMTLResource)lease.Texture), Filled: false))).Map(resource => (row.Lease, Resource: resource)))
                  from made in scope.Issued(plan, written.Map(static row => row.Resource).Strict())
                  from results in written.MapM(row => IO.lift(row.Lease.Match(
                      Some: static lease => new RunOutput(lease),
                      None: () => (row.Resource.Object || made.Find((0, row.Resource.Role))).ToFin(Fault.Of(MetalReason.Missing, row.Resource.Role)).Bind(Written))))
                  select outputs is [KernelOutput.Picture] && results is [var alone] ? Alone(alone) : new Made(results.Strict());

        private IO<HashMap<(int Operation, uint Role), IMTLResource>> Issued(KernelPlan plan, Seq<PlannedResource> written)
            => from read in plan.Reads.MapM(read => scope.Standing(read.Role, new PlannedSource(read.Resource)))
               from stream in plan.Kept.Traverse(scope.Kept).As()
               from shaders in IO.lift(() => GraphicsSession.Shaders(scope.Renderer, plan.Library))
               from record in IO.lift(() => plan.Record())
               let owner = scope.Stream.Resources.Hold(record.Owner)
               from made in scope.Record([
                   new PlannedOperation(plan.Planner, _ => record.Address, plan.Size, read.Filter(static resource => resource.Object.IsSome) + written) {
                       Wanted = written.Fold(0UL, static (wanted, resource) => wanted | resource.Bit), Stream = stream, Shaders = shaders,
                   },
               ], plan.Library)
               select made;
    }

    private static Made Alone(RunOutput result) => result switch { TextureLease lease => new Made(lease.Texture), IMTLTexture texture => new Made(texture), BufferRange rows => new Made(rows) };

    private static Fin<RunOutput> Written(IMTLResource resource)
        => resource switch {
            IMTLTexture texture => new RunOutput(texture),
            IMTLBuffer buffer => new RunOutput(new BufferRange(buffer)),
            _ => Fault.Of(MetalReason.Missing, resource.GetType()),
        };
}
