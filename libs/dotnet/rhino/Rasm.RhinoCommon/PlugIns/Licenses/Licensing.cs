using System.Drawing;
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

public sealed record LicenseOwner(string Name, string Organization);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Licensing {

    // --- [STATE]

    private static readonly Atom<Option<(HostMembers Members, Option<LicenseDefinition> License)>> s_bound = Atom(Option<(HostMembers Members, Option<LicenseDefinition> License)>.None);

    internal static IO<Unit> Held(HostMembers members, Option<LicenseDefinition> license)
        => s_bound.SwapIO(_ => Some((members, license))) >> Products.Released(IO.lift(static () => ignore(s_bound.Swap(static _ => None))));

    private static IO<(HostMembers Members, Option<LicenseDefinition> License)> Bound
        => IO.lift(static () => s_bound.Value.ToFin(Fault.Of(RhinoReason.Unavailable, typeof(HostMembers))));

    // --- [REQUESTS]

    internal static IO<Unit> Request(LicenseDefinition license)
        => from bound in Bound
           from icon in Banner
           from granted in IO.lift(() => guard(license.Request switch {
               LicenseRequest.Capabilities { Of: var capabilities, TextMask: var mask } => bound.Members.GetLicense(capabilities, mask.ValueUnsafe(), Validator(license.Validate), LeaseHandler(license.LeaseChanged, icon)),
               LicenseRequest.Build { Of: var build } => bound.Members.GetLicenseByBuildType(build, Validator(license.Validate), LeaseHandler(license.LeaseChanged, icon)),
           }, Errors.Cancelled).ToFin())
           select unit;

    private static IO<Option<Icon>> Banner
        => IO.lift(static () => Session.Assembly.Map(IconResource.PlugIn)).Bind(static glyph => glyph.Traverse(static art => Icons.DrawingIcon(art, IconSlot.Banner)).As());

    // --- [STATUS]

    public static HostEvent<Option<LicenseStatus>> Status(Guid product)
        => HostEvent.Of<LicenseStateChangedEventArgs>(static handler => RhinoApp.LicenseStateChanged += handler, static handler => RhinoApp.LicenseStateChanged -= handler)
            .Choose(_ => Some(Optional(LicenseUtils.GetOneLicenseStatus(product))));

    public static IO<Seq<LicenseStatus>> All => IO.lift(static () => Conversions.Rows(LicenseUtils.GetLicenseStatus()));

    public static IO<Option<LicenseOwner>> Owner
        => Bound.Bind(static bound => IO.lift(() => bound.Members.GetLicenseOwner(out string owner, out string organization) ? Some(new LicenseOwner(owner, organization)) : None));

    // --- [OPERATIONS]

    public static IO<Unit> Run(LicenseOperation operation, Option<Guid> product = default)
        => operation switch {
            LicenseOperation.Return => Bound.Bind(bound => Decided(operation, bound.Members.ReturnLicense)),
            LicenseOperation.Enter { Build: var build, Standalone: var standalone } =>
                from bound in Bound
                from license in IO.lift(bound.License.ToFin(Fault.Of(RhinoReason.Missing, typeof(LicenseDefinition))))
                from icon in Banner
                from entered in Decided(operation, () => bound.Members.AskUserForLicense(
                    build,
                    standalone,
                    license.Request switch {
                        LicenseRequest.Capabilities { TextMask: var mask } => mask.ValueUnsafe(),
                        LicenseRequest.Build => null,
                    },
                    RhinoEtoApp.MainWindow,
                    Validator(license.Validate),
                    LeaseHandler(license.LeaseChanged, icon)))
                select entered,
            LicenseOperation.SetCapabilities { Capabilities: var capabilities, TextMask: var mask, License: var license }
                => Bound.Bind(bound => IO.lift(() => bound.Members.SetLicenseCapabilities(mask.ValueUnsafe(), capabilities, license))),
            LicenseOperation.Validate { Cdkey: var cdkey } => Decided(operation, () => LicenseUtils.ShowLicenseValidationUi(cdkey)),
            LicenseOperation.LogIn => Decided(operation, LicenseUtils.LoginToCloudZoo),
            LicenseOperation.LogOut => Decided(operation, LicenseUtils.LogoutOfCloudZoo),
            LicenseOperation.CheckOut => Product(product).Bind(id => Decided(operation, () => LicenseUtils.CheckOutLicense(id))),
            LicenseOperation.CheckIn => Product(product).Bind(id => Decided(operation, () => LicenseUtils.CheckInLicense(id))),
            LicenseOperation.Convert => Product(product).Bind(id => Decided(operation, () => LicenseUtils.ConvertLicense(id))),
            LicenseOperation.Delete => Product(product).Bind(id => Decided(operation, () => LicenseUtils.DeleteLicense(id))),
            LicenseOperation.ChangeKey => Product(product).Bind(id => Decided(operation, () => RhinoApp.ChangeLicenseKey(id))),
            LicenseOperation.Buy => Product(product).Bind(static id => IO.lift(() => LicenseUtils.ShowBuyLicenseUi(id))),
        };

    private static IO<Guid> Product(Option<Guid> product)
        => product.Match(Some: static id => IO.pure(id), None: static () => IO.lift(static () => Session.PlugIn.Map(static plugIn => plugIn.LicenseId)));

    private static IO<Unit> Decided(LicenseOperation operation, Func<bool> call) => IO.lift(() => Fault.Unless(call(), RhinoReason.Declined, operation));

    // --- [CALLBACKS]

    private static ValidateProductKeyDelegate Validator(Func<string, IO<LicenseData>> validate)
        => (productKey, out licenseData) => {
            (ValidateResult result, licenseData) = Session.Run(
                    validate(productKey)
                        .Map(static data => (ValidateResult.Success, data))
                        .Catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure((ValidateResult.ErrorHideMessage, new LicenseData())))
                        .Catch(static error => error.IsExpected, static error => IO.pure((ValidateResult.ErrorShowMessage, new LicenseData { ErrorMessage = error.Messages() })))
                        .As(),
                    $"{nameof(LicenseDefinition)}.{nameof(LicenseDefinition.Validate)}")
                .IfFail((ValidateResult.ErrorShowMessage, new LicenseData()));
            return result;
        };

    private static OnLeaseChangedDelegate LeaseHandler(Func<Option<LicenseLease>, IO<Unit>> leaseChanged, Option<Icon> icon)
        => (args, out answer) => {
            _ = Session.Run(leaseChanged(args.Lease is { LeaseId.Length: > 0 } lease ? Some(lease) : None), $"{nameof(LicenseDefinition)}.{nameof(LicenseDefinition.LeaseChanged)}");
            answer = icon.ValueUnsafe();
        };
}
