internal import CustomDump
internal import Testing

@testable internal import Host

// --- [TESTS] ---------------------------------------------------------------------------

struct DeviceModelTests {
    @Test func combinedAndSingleLevelsUseTheWholeDeviceSymbol() throws {
        let model = try #require(DeviceModel.Identifier(vendorID: 76, productID: 8_228)?.model)
        #expect(model.symbol() == "airpods.pro.gen1")
        expectNoDifference(model.symbol(for: .combined), model.symbol(for: .single))
        #expect(model.symbol(for: .chargingCase) == "airpods.pro.gen1.chargingcase.wireless.fill")
    }

    @Test func aMissingVariantHasNoSubstitute() throws {
        let model = try #require(DeviceModel.Identifier(vendorID: 76, productID: 8_202)?.model)
        #expect(model.symbol() != nil)
        #expect(model.symbol(for: .chargingCase) == nil)
    }

    @Test(arguments: [("iPhone19,4", .phone), ("iPad", .tablet), ("AirPods3,1", .headphones), ("unregistered-device", nil)] as [(String, DeviceModel.Category?)]) func aModelCodeTellsItsFamily(
        code: String, kind: DeviceModel.Category?
    ) { expectNoDifference(DeviceModel(code: code)?.kind, kind) }

    @Test func theCatalogUsesBothVendorAndProduct() throws {
        let model = try #require(DeviceModel.Identifier(vendorID: 76, productID: 8_212)?.model)
        #expect(model.kind == .headphones)
        #expect(model.symbol(for: .left) == "airpods.pro.gen1.left")
        #expect(model.symbol(for: .right) == "airpods.pro.gen1.right")
        #expect(DeviceModel.Identifier(vendorID: 1_133, productID: 8_212)?.model == nil)
        #expect(DeviceModel.Identifier(vendorID: 76, productID: 1)?.model == nil)
    }

    @Test func anUnlistedProductStillHasAnIdentifier() throws {
        let identifier = try #require(DeviceModel.Identifier(vendorID: 1_133, productID: 8_212))
        #expect(identifier.vendorID == 1_133)
        #expect(identifier.productID == 8_212)
        #expect(identifier.model == nil)
        #expect(DeviceModel.Identifier(vendorID: -1, productID: 1) == nil)
        #expect(DeviceModel.Identifier(vendorID: 1, productID: nil) == nil)
    }

    @Test func aDeclaredCodeTakesPrecedenceOverTheBluetoothIdentifier() {
        let product = DeviceModel.Identifier(vendorID: 76, productID: 8_212)
        #expect(DeviceModel(code: "iPad", identifier: product)?.kind == .tablet)
        #expect(DeviceModel(code: "unregistered-device", identifier: product)?.kind == .headphones)
    }
}
