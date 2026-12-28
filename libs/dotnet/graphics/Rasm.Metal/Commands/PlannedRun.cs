using System.ComponentModel;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pictures;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Commands;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PlannedRun {
    extension(CommandScope scope) {
        [Description("Records a plan of any library between the pictures it reads and those that read it")]
        internal IO<Made> Planned(Node node, KernelPlan plan, Seq<KernelOutput> outputs)
            => (outputs, plan.Writes) is ([KernelOutput.Picture { Channels: 4 } only], [var role])
                ? scope.Produced(node, only.Extent.IfNone(plan.Size), destination => scope.Issued(plan, [new(role, Some<IMTLResource>(destination.Texture), Filled: false)]).Map(static _ => unit)).Map(static image => new Made(image))
                : from stated in IO.lift(Fault.Unless(outputs.Count == plan.Writes.Count && outputs.ForAll(static output => output is not KernelOutput.Updated), ImagingReason.Mismatch, (outputs.Count, plan.Writes.Count)))
                  from made in scope.Issued(plan, plan.Writes.Map(static role => new PlannedResource(role, None, Filled: false)).Strict())
                  from written in plan.Writes.MapM(role => IO.lift(made.Find((0, role)).ToFin(Fault.Of(MetalReason.Missing, role)).Bind(Written)))
                  select new Made(written.Strict());

        private IO<HashMap<(int Operation, uint Role), IMTLResource>> Issued(KernelPlan plan, Seq<PlannedResource> written)
            => from read in plan.Reads.MapM(read => scope.Argument(read.Resource).Bind(argument => scope.Given(read.Role, argument)))
               from stream in plan.Kept.Traverse(key => scope.Kept(key)).As()
               from shaders in IO.lift(() => GraphicsSession.Shaders(scope.Renderer, plan.Library))
               from record in IO.lift(() => plan.Record())
               let owner = scope.Stream.Resources.Hold(record.Owner)
               from made in scope.Record([
                   new PlannedOperation(plan.Planner, _ => record.Address, plan.Size, read.Somes() + written) {
                       Wanted = written.Fold(0UL, static (wanted, resource) => wanted | resource.Bit), Stream = stream, Shaders = shaders,
                   },
               ], plan.Library)
               select made;

        private IO<Option<PlannedResource>> Given(uint role, KernelArgument argument)
            => argument switch {
                Option<IMTLTexture> texture => IO.pure(texture.Map(held => new PlannedResource(role, Some<IMTLResource>(held), Filled: true))),
                KernelBuffer rows => rows switch {
                    BufferRange range => IO.pure(Some(new PlannedResource(role, Some<IMTLResource>(range.Buffer), Filled: true) { Offset = range.Offset })),
                    BoundRecord<KernelSource> { Handles.IsEmpty: true, Bytes: var bytes } => IO.lift(() => scope.Renderer.Textures.Leased<byte>(bytes.Span).Map(scope.Stream.Resources.Hold))
                        .Map(lease => Some(new PlannedResource(role, Some<IMTLResource>(lease.Buffer), Filled: true))),
                    BoundRecord<KernelSource> => IO.fail<Option<PlannedResource>>(Fault.Of(ImagingReason.Unsupported, (role, nameof(KernelRows.Stated)))),
                },
            };
    }

    private static Fin<RunOutput> Written(IMTLResource resource)
        => resource switch {
            IMTLTexture texture => new RunOutput(texture),
            IMTLBuffer buffer => new RunOutput(new BufferRange(buffer)),
            _ => Fault.Of(MetalReason.Missing, resource.GetType()),
        };
}
