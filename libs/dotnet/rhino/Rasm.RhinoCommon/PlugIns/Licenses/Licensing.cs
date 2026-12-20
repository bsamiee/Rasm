using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Telemetry;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns.Licenses;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LicenseDefinition(LicenseRequest Request, Func<string, IO<LicenseData>> Validate, Func<Option<LicenseLease>, IO<Unit>> LeaseChanged);

public closed record LicenseRequest {
    public sealed record Capabilities(LicenseCapabilities Of, Option<string> TextMask) : LicenseRequest;

    public sealed record Build(LicenseBuildType Of) : LicenseRequest;
}

public closed record LicenseOperation {
    public sealed record Return : LicenseOperation;

    public sealed record CheckOut : LicenseOperation;

    public sealed record CheckIn : LicenseOperation;

    public sealed record Convert : LicenseOperation;

    public sealed record Delete : LicenseOperation;

    public sealed record ChangeKey : LicenseOperation;

    public sealed record Enter(LicenseBuildType Build, bool Standalone) : LicenseOperation;

    public sealed record Validate(string Cdkey) : LicenseOperation;

    public sealed record Buy : LicenseOperation;

    public sealed record LogIn : LicenseOperation;

    public sealed record LogOut : LicenseOperation;

    public sealed record SetCapabilities(LicenseCapabilities Capabilities, Option<string> TextMask, Guid License) : LicenseOperation;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Licensing {

    // --- [STATE]

    private static readonly AtomHashMap<HostSession, (HostMembers Members, Option<LicenseDefinition> License)> s_bound =
        AtomHashMap<HostSession, (HostMembers, Option<LicenseDefinition>)>();

    internal static IO<Unit> Held(HostSession owner, HostMembers members, Option<LicenseDefinition> license)
        => Scopes.Released(() => s_bound.Remove(owner)) >> IO.lift(() => s_bound.AddOrUpdate(owner, (members, license)));

    private static IO<(HostMembers Members, Option<LicenseDefinition> License)> Bound
        => IO.lift(static () => Session.Assembly.Bind(Session.For)
            .Bind(static owner => s_bound.Find(owner).ToFin(Fault.Of(RhinoReason.Unavailable, owner.Assembly))));

    // --- [REQUESTS]

    internal static IO<Unit> Request(HostMembers members, LicenseDefinition license)
        => Callbacks(license).Bind(callbacks => IO.lift(() => guard(license.Request switch {
            LicenseRequest.Capabilities { Of: var capabilities, TextMask: var mask } => members.GetLicense(capabilities, mask.ValueUnsafe(), callbacks.Validate, callbacks.Lease),
            LicenseRequest.Build { Of: var build } => members.GetLicenseByBuildType(build, callbacks.Validate, callbacks.Lease),
        }, Errors.Cancelled).ToFin())).OnMainThread;

    // --- [STATUS]

    public static HostEvent<Option<LicenseStatus>> Status(Guid product)
        => HostEvent.Of<LicenseStateChangedEventArgs>(static handler => RhinoApp.LicenseStateChanged += handler, static handler => RhinoApp.LicenseStateChanged -= handler)
            .Choose(args => Some(args.CallingRhinoCommonAllowed ? Optional(LicenseUtils.GetOneLicenseStatus(product)) : Option<LicenseStatus>.None));

    public static IO<Seq<LicenseStatus>> All => IO.lift(static () => Conversions.Rows(LicenseUtils.GetLicenseStatus())).OnMainThread;

    public static IO<Option<(string Name, string Organization)>> Owner
        => Bound.Bind(static bound => IO.lift(() => bound.Members.GetLicenseOwner(out string owner, out string organization) ? Some((owner, organization)) : None)).OnMainThread;

    // --- [OPERATIONS]

    public static IO<Unit> Run(LicenseOperation operation, Option<Guid> product = default) {
        IO<Guid> target = product.Match(
            Some: static id => IO.lift(Conversions.Present(id).ToFin(Fault.Of(RhinoReason.Invalid, id))),
            None: () => IO.lift(() => operation is LicenseOperation.ChangeKey ? Session.Product : Session.PlugIn.Map(static plugIn => plugIn.LicenseId)));

        IO<Unit> ForProduct(Func<Guid, bool> request) => target.Bind(id => Decided(operation, () => request(id)));

        return (operation switch {
            LicenseOperation.Return when product.IsNone => Bound.Bind(bound => Decided(operation, bound.Members.ReturnLicense)),
            LicenseOperation.Return => ForProduct(LicenseUtils.ReturnLicense),
            LicenseOperation.Enter { Build: var build, Standalone: var standalone } => Attended(
                from bound in Bound
                from license in IO.lift(bound.License.ToFin(Fault.Of(RhinoReason.Missing, typeof(LicenseDefinition))))
                from callbacks in Callbacks(license)
                from entered in Decided(operation, () => bound.Members.AskUserForLicense(
                    build, standalone, license.Request is LicenseRequest.Capabilities request ? request.TextMask.ValueUnsafe() : null,
                    RhinoEtoApp.MainWindow, callbacks.Validate, callbacks.Lease))
                select entered),
            LicenseOperation.SetCapabilities { Capabilities: var capabilities, TextMask: var mask, License: var license }
                => Bound.Bind(bound => IO.lift(() => bound.Members.SetLicenseCapabilities(mask.ValueUnsafe(), capabilities, license))),
            LicenseOperation.Validate { Cdkey: var cdkey } => Attended(Decided(operation, () => LicenseUtils.ShowLicenseValidationUi(cdkey))),
            LicenseOperation.LogIn => Attended(Decided(operation, LicenseUtils.LoginToCloudZoo)),
            LicenseOperation.LogOut => Attended(Decided(operation, LicenseUtils.LogoutOfCloudZoo)),
            LicenseOperation.CheckOut => ForProduct(LicenseUtils.CheckOutLicense),
            LicenseOperation.CheckIn => ForProduct(LicenseUtils.CheckInLicense),
            LicenseOperation.Convert => ForProduct(LicenseUtils.ConvertLicense),
            LicenseOperation.Delete => ForProduct(LicenseUtils.DeleteLicense),
            LicenseOperation.ChangeKey => Attended(ForProduct(RhinoApp.ChangeLicenseKey)),
            LicenseOperation.Buy => Attended(target.Bind(static id => IO.lift(() => LicenseUtils.ShowBuyLicenseUi(id)))),
        }).OnMainThread;
    }

    private static IO<Unit> Attended(IO<Unit> interactive)
        => HostLifecycle.Unattended.Bind(unattended => unattended ? IO.fail<Unit>(Errors.Cancelled) : interactive);

    private static IO<Unit> Decided(LicenseOperation operation, Func<bool> call) => IO.lift(() => Fault.Unless(call(), RhinoReason.Declined, operation));

    // --- [CALLBACKS]

    private static IO<(ValidateProductKeyDelegate Validate, OnLeaseChangedDelegate Lease)> Callbacks(LicenseDefinition license)
        => from owner in IO.lift(static () => Session.Assembly.Bind(Session.For))
           let glyph = IconResource.PlugIn(owner.Assembly)
           from icon in glyph.Traverse(static art => Icons.DrawingIcon(art, IconSlot.Banner)).As()
           select (Validate: (ValidateProductKeyDelegate)((productKey, out licenseData) => {
               Fin<LicenseData> result = owner.Run(IO.lift(() => license.Validate(productKey)).Flatten(), nameof(LicenseDefinition.Validate));
               licenseData = result.IfFail(static error => new LicenseData { ErrorMessage = error.Messages() });
               return result.Match(Succ: static _ => ValidateResult.Success,
                   Fail: static error => error.IsCancellation ? ValidateResult.ErrorHideMessage : ValidateResult.ErrorShowMessage);
           }), Lease: (OnLeaseChangedDelegate)((args, out answer) => {
               answer = icon.ValueUnsafe();
               _ = owner.Run(IO.lift(() => license.LeaseChanged(args.Lease is { LeaseId.Length: > 0 } lease ? Some(lease) : None)).Flatten(),
                   nameof(LicenseDefinition.LeaseChanged));
           }));
}
