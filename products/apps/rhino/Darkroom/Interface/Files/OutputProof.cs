using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text;
using Darkroom.Output;
using Darkroom.Queue.Frames;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Metal.Frames;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Interface.Files;

internal closed record OutputProof(FilePath Path) {
    internal Option<Guid> Delivery { get; init; }
    internal sealed record Planned(FilePath Path) : OutputProof(Path) {
        internal Option<(LayerKey Layer, float Exposure)> Focus { get; init; }
        internal Option<KeptGeneration> Source { get; init; }
        internal Option<int> Target { get; init; }

        internal Option<PlannedFile> Locate(DeliveryPlan plan) => Source.Bind(source => plan.Files.Find(file => file.Frame == Some(source) && file.Target == Target))
            || plan.Files.Find(file => file.Destination == Path);
    }
    internal sealed record Reading(FilePath Path, Guid Request) : OutputProof(Path);
    internal sealed record Read(FilePath Path, Guid Request, Fin<Inspection> Result) : OutputProof(Path) {
        internal Option<Detail> Focus { get; init; }
    }

    internal sealed record Detail(int Sheet, Option<string> Channel = default, float Exposure = 0f);
    internal sealed record Sheet(string Label, IO<PixelFrame> Image, Option<DisplayMapping> Mapping = default) {
        internal Seq<(string Name, IO<PixelFrame> Image)> Components { get; init; }
        internal Option<PixelExtent> Extent { get; init; }
        internal bool Deep { get; init; }
    }
    internal sealed record Inspection(Option<CameraView> Camera, Option<double> Density, UnitSystem PrintUnit, Seq<Sheet> Sheets);

    private static readonly StoreCodec<CameraView> s_camera = DictionaryCodec.Info<CameraView>();
    private static readonly ConditionalWeakTable<RhinoDoc, Inspector> s_inspectors = [];

    private sealed class Inspector {
        private readonly Lock _gate = new();
        private CancellationTokenSource? _active;

        internal CancellationTokenSource Start(CancellationToken token) {
            CancellationTokenSource next = CancellationTokenSource.CreateLinkedTokenSource(token);
            lock (_gate) {
                _active?.Cancel();
                _active = next;
            }

            return next;
        }

        internal void Finish(CancellationTokenSource finished) {
            lock (_gate) {
                _active = ReferenceEquals(_active, finished) ? null : _active;
                finished.Dispose();
            }
        }

        internal void Cancel() {
            lock (_gate) _active?.Cancel();
        }
    }

    private sealed record FileStamp(Option<(ulong VolumeId, ulong FileId)> Identity, long Length, DateTime Changed) {
        internal static IO<FileStamp> Read(FilePath path) => from identity in FilePublication.Identity(path, follow: true)
                                                             from metadata in IO.lift(() => new FileInfo(path.To()))
                                                             from result in IO.lift(() => new FileStamp(identity, metadata.Length, metadata.LastWriteTimeUtc))
                                                             select result;

        internal IO<Unit> Check(FilePath path)
            => Read(path).Bind(current => IO.lift(Fault.Unless(current == this, StorageReason.Contended, path)));

        internal IO<T> Held<T>(FilePath path, IO<T> read)
            => Check(path) >> read.Bind(value => Check(path).Map(_ => value));
    }

    internal static IO<Unit> Open(DarkroomState room, FilePath path, Option<Guid> delivery)
        => Inspect(room, path, delivery, background: true);

    internal static IO<Unit> Inspect(DarkroomState room, FilePath path, Option<Guid> delivery = default, bool background = false)
        => IO.env.Bind(scope => IO.lift(() => s_inspectors.GetOrCreateValue(room.Document)).Bind(inspector =>
            IO.lift(() => inspector.Start(background ? CancellationToken.None : scope.Token)).Bind(source => {
                CancellationToken token = source.Token;
                Reading pending = new(path, Guid.CreateVersion7()) { Delivery = delivery };
                IO<Unit> read = ReadFile(room.Document, pending, token, LocalText.Culture);
                return background
                    ? IO.lift(() => ignore(Session.StartAsync(read, nameof(OutputProof)).ContinueWith(
                        _ => inspector.Finish(source), CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default)))
                    : read.Ensuring(IO.lift(() => inspector.Finish(source)));
            }).Uninterrupted));

    private static IO<Unit> ReadFile(RhinoDoc doc, Reading pending, CancellationToken token, CultureInfo culture)
        => from announced in DarkroomState.Write(doc, view => token.IsCancellationRequested ? view : view with { OutputProof = Some<OutputProof>(pending) })
           from started in Session.Detached(IO.liftVAsync(async scope => {
               using CancellationTokenSource linked = CancellationTokenSource.CreateLinkedTokenSource(token, scope.Token);
               return await ReadInspection(pending.Path, culture).RunAsync(linked.Token).ConfigureAwait(false);
           }))
           from result in IO.liftAsync(() => started).Uninterrupted
           from adopted in DarkroomState.Write(doc, view => view.OutputProof == Some<OutputProof>(pending) ? view with {
               OutputProof = Conversions.Present<OutputProof>(!token.IsCancellationRequested, new Read(pending.Path, pending.Request, result) { Delivery = pending.Delivery }),
           } : view)
           select unit;

    private static IO<Inspection> ReadInspection(FilePath path, CultureInfo culture)
        => from stamp in FileStamp.Read(path)
           from metadata in ImageDecoding.Metadata(path.To())
           let camera = metadata.Fields.Find(nameof(CameraView)).Bind(text =>
               s_camera.Decode(new EncodedBytes(CodecKind.Json, Encoding.UTF8.GetBytes(text))).ToOption())
           let units = metadata.Fields.Find(nameof(Rhino.Render.RenderSettings.ImageUnitSystem)).Bind(static text =>
               Enum.TryParse(text, out UnitSystem held) ? Some(held) : None)
           from sheets in ProofImages.Read(path, metadata.Fields.ContainsKey(nameof(OutputExport.StMap)), culture)
           from stable in stamp.Check(path)
           select new OutputProof.Inspection(camera, metadata.Density, units.IfNone(UnitSystem.Inches),
               sheets.Map(sheet => sheet with {
                   Image = stamp.Held(path, sheet.Image),
                   Components = sheet.Components.Map(component => (component.Name, stamp.Held(path, component.Image))).Strict(),
               }).Strict());

    internal static IO<Unit> Cancel(RhinoDoc doc)
        => IO.lift(() => {
            _ = s_inspectors.TryGetValue(doc, out Inspector? inspector);
            inspector?.Cancel();
        });

    internal static IO<Unit> Select(DarkroomState room, FilePath path, Guid plan, bool inspectWritten = true)
        => (inspectWritten && room.Delivery.Written.ContainsKey(path),
            room.View.OutputProof.Exists(proof => proof.Path == path && proof.Delivery == Some(plan) && proof is Reading or Read { Result.IsSucc: true })) switch {
                (true, true) => unitIO,
                (true, false) => Open(room, path, Some(plan)),
                _ => room.Delivery.Plan.Filter(current => current.Key == plan).Bind(current => current.Files.Find(file => file.Destination == path))
                    .Map(file => Cancel(room.Document) >> Plan(room, plan, file)).IfNone(unitIO),
            };

    internal static IO<Unit> Plan(DarkroomState room, Guid plan, PlannedFile file, Option<(LayerKey Layer, float Exposure)> focus = default)
        => DarkroomState.Write(room.Document, view => view.OutputProof == room.View.OutputProof ? view with {
            OutputProof = Some<OutputProof>(new Planned(file.Destination) { Delivery = Some(plan), Focus = focus, Source = file.Frame, Target = file.Target }),
        } : view);

    internal static IO<Unit> Focus(RhinoDoc doc, Read proof, Func<Option<Detail>, Option<Detail>> change)
        => DarkroomState.Write(doc, view => view.OutputProof.Map<OutputProof>(current => current is Read live && live.Request == proof.Request
            ? live with { Focus = change(live.Focus) } : current).Map(next => view with { OutputProof = Some(next) }).IfNone(view));

    internal static IO<Unit> Close(RhinoDoc doc)
        => Cancel(doc) >> DarkroomState.Write(doc, static view => view with { OutputProof = None });

    internal static IO<Unit> Back(Func<Func<DarkroomView, DarkroomView>, IO<Unit>> write)
        => write(static view => view with {
            OutputProof = view.OutputProof.Bind(static proof => proof switch {
                OutputProof.Planned { Focus.IsSome: true } plan => Some<OutputProof>(plan with { Focus = None }),
                OutputProof.Read { Focus.IsSome: true } opened => Some<OutputProof>(opened with { Focus = None }),
                OutputProof.Planned or OutputProof.Read or OutputProof.Reading => None,
            })
        });

}
