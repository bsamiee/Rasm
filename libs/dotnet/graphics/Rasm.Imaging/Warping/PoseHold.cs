using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Video;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PoseDuration(ushort Object, [property: Range(1, 6)] int Frames) {
    [Description("Model object whose number the frame gives, in place of the stated one")]
    public Option<Guid> Owner { get; init; }
}

public sealed record PoseHold : IEffect<PoseHold> {
    public static PoseHold Default { get; } = new();

    [Description("Objects from back to front and how many frames each drawing lasts")]
    public Seq<PoseDuration> Poses { get; init; }

    public PlaneRole Objects { get; init; } = PlaneRole.ObjectId;

    [Description("Motion of the camera alone, without that of the subjects")]
    public Option<PlaneRole> Camera { get; init; }

    [Description("How to read the camera vectors. A zero span means pixels back one frame")]
    public shading_motion_field Vectors { get; init; }

    [Description("Clean plate in scene light for ground a moving object hides")]
    public Option<PlaneRole> Plate { get; init; }

    public bool Idle => Poses.ForAll(static pose => pose.Frames is 1);

    public EffectNeeds Needs => new() {
        Time = true, Shot = true, Guides = [Objects, .. Camera.ToSeq(), .. Plate.ToSeq()], Owners = Poses.Choose(static pose => pose.Owner),
    };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Playback.Filter(_ => !Idle).Traverse(shot => StreamFrame.Streamed(this, input, context, shot.Rate, static (settings, picture, known) =>
            from objects in known.Required(settings.Objects)
            from camera in settings.Camera.Traverse(known.Required).As()
            from plate in settings.Plate.Traverse(known.Required).As()
            let poses = settings.Poses.Choose(pose => pose.Owner.Match(Some: known.Owners.Find, None: () => Some(pose.Object)).Map(index => pose with { Object = index }))
            select (StreamFrame)new PoseFrame(known.Decoded(picture), poses, objects, camera, plate) { Vectors = settings.Vectors })).As()
            .Map(frame => frame.Map<EffectResult>(held => context.Encoded(context.Generated(held))));
}

public sealed record PoseFrame(Picture Picture, Seq<PoseDuration> Poses, Picture Objects, Option<Picture> Camera, Option<Picture> Plate) : StreamFrame(Picture) {
    public shading_motion_field Vectors { get; init; }
}
