using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns.Licenses;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union LicenseRequest(LicenseBuildType, LicenseCapabilities);

public sealed record LicenseDefinition(LicenseRequest Request, Func<string, IO<LicenseData>> Validate, Func<Option<LicenseLease>, IO<Unit>> LeaseChanged) {
    public Option<string> TextMask { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Licensing {
    private static readonly AtomHashMap<HostSession, (HostMembers Members, Option<LicenseDefinition> License)> s_bound =
        AtomHashMap<HostSession, (HostMembers, Option<LicenseDefinition>)>();

    internal static IO<Unit> Held(HostSession owner, HostMembers members, Option<LicenseDefinition> license)
        => Scopes.Released(() => s_bound.Remove(owner)) >> IO.lift(() => s_bound.AddOrUpdate(owner, (members, license)));

    private static IO<(HostMembers Members, Option<LicenseDefinition> License)> Bound
        => IO.lift(static () => Session.Current
            .Bind(static owner => s_bound.Find(owner).ToFin(Fault.Of(RhinoReason.Unavailable, owner.Assembly))));

    // --- [REQUESTS]

    internal static IO<Unit> Request(HostMembers members, LicenseDefinition license)
        => Callbacks(license).Bind(callbacks => IO.lift(() => guard(license.Request switch {
            LicenseBuildType build => members.GetLicenseByBuildType(build, callbacks.Validate, callbacks.Lease),
            LicenseCapabilities capabilities => members.GetLicense(capabilities, license.TextMask.ValueUnsafe(), callbacks.Validate, callbacks.Lease),
            null => false,
        }, Errors.Cancelled).ToFin())).OnMainThread;

    // --- [STATUS]

    public static HostEvent<Option<LicenseStatus>> Status(Guid product)
        => HostEvent.Of<LicenseStateChangedEventArgs>(static handler => RhinoApp.LicenseStateChanged += handler, static handler => RhinoApp.LicenseStateChanged -= handler)
            .Choose(args => Some(args.CallingRhinoCommonAllowed ? Optional(LicenseUtils.GetOneLicenseStatus(product)) : Option<LicenseStatus>.None));

    public static IO<Seq<LicenseStatus>> All => IO.lift(static () => Conversions.Rows(LicenseUtils.GetLicenseStatus())).OnMainThread;

    public static IO<Option<(string Name, string Organization)>> Owner
        => Bound.Bind(static bound => IO.lift(() => bound.Members.GetLicenseOwner(out string owner, out string organization) ? Some((owner, organization)) : None)).OnMainThread;

    // --- [ACTIONS]

    public static IO<Unit> Enter(LicenseBuildType build, bool standalone)
        => (from interactive in HostLifecycle.Interactive
            from bound in Bound
            from license in IO.lift(bound.License.ToFin(Fault.Of(RhinoReason.Missing, typeof(LicenseDefinition))))
            from callbacks in Callbacks(license)
            from entered in IO.lift(() => Fault.Unless(bound.Members.AskUserForLicense(
                build, standalone, license.TextMask.ValueUnsafe(), RhinoEtoApp.MainWindow, callbacks.Validate, callbacks.Lease), RhinoReason.Declined, build))
            select entered).OnMainThread;

    public static IO<Unit> Return(Option<Guid> product = default)
        => product.IsSome
            ? Asked(product, LicenseUtils.ReturnLicense)
            : Bound.Bind(static bound => IO.lift(() => Fault.Unless(bound.Members.ReturnLicense(), RhinoReason.Declined, nameof(Return)))).OnMainThread;

    public static IO<Unit> CheckOut(Option<Guid> product = default) => Asked(product, LicenseUtils.CheckOutLicense);

    public static IO<Unit> CheckIn(Option<Guid> product = default) => Asked(product, LicenseUtils.CheckInLicense);

    public static IO<Unit> Convert(Option<Guid> product = default) => Asked(product, LicenseUtils.ConvertLicense);

    public static IO<Unit> Delete(Option<Guid> product = default) => Asked(product, LicenseUtils.DeleteLicense);

    public static IO<Unit> ChangeKey(Option<Guid> product = default)
        => HostLifecycle.Interactive >> IO.lift(() => product.Match(Some: Fin.Succ, None: static () => Session.Product)).Bind(id => Asked(id, RhinoApp.ChangeLicenseKey));

    public static IO<Unit> Buy(Option<Guid> product = default)
        => (HostLifecycle.Interactive >> Licensed(product).Bind(static id => IO.lift(() => LicenseUtils.ShowBuyLicenseUi(id)))).OnMainThread;

    public static IO<Unit> Validate(string cdkey) => Shown(() => LicenseUtils.ShowLicenseValidationUi(cdkey));

    public static IO<Unit> LogIn => Shown(LicenseUtils.LoginToCloudZoo);

    public static IO<Unit> LogOut => Shown(LicenseUtils.LogoutOfCloudZoo);

    public static IO<Unit> SetCapabilities(LicenseCapabilities capabilities, Guid license, Option<string> textMask = default)
        => Bound.Bind(bound => IO.lift(() => bound.Members.SetLicenseCapabilities(textMask.ValueUnsafe(), capabilities, license))).OnMainThread;

    private static IO<Unit> Shown(Func<bool> dialog, [CallerMemberName] string operation = "")
        => (HostLifecycle.Interactive >> IO.lift(() => Fault.Unless(dialog(), RhinoReason.Declined, operation))).OnMainThread;

    private static IO<Unit> Asked(Option<Guid> product, Func<Guid, bool> request, [CallerMemberName] string operation = "")
        => Licensed(product).Bind(id => IO.lift(() => Fault.Unless(request(id), RhinoReason.Declined, (operation, id)))).OnMainThread;

    private static IO<Guid> Licensed(Option<Guid> product)
        => IO.lift(() => product.Match(
            Some: static id => Conversions.Present(id).ToFin(Fault.Of(RhinoReason.Invalid, id)),
            None: static () => Session.PlugIn.Map(static plugIn => plugIn.LicenseId)));

    // --- [CALLBACKS]

    private static IO<(ValidateProductKeyDelegate Validate, OnLeaseChangedDelegate Lease)> Callbacks(LicenseDefinition license)
        => from owner in IO.lift(static () => Session.Current)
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
