internal import Foundation
internal import ImagingLayout
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

struct ImageColorRecordTests {
    @Test func compressesTheLimitOfAGamutOntoItsBoundary() {
        let record = Gamut_compression_parameters(threshold: SIMD3(0.815, 0.803, 0.88), limit: SIMD3(1.147, 1.264, 1.312), power: 1.2)
        let channels = [(record.threshold.x, record.scale.x, 1.147), (record.threshold.y, record.scale.y, 1.264), (record.threshold.z, record.scale.z, 1.312)]
        channels.forEach { threshold, scale, limit in
            let (start, reach) = (Double(threshold), Double(scale))
            let over: Double = (limit - start) / reach
            let divisor: Double = pow(1 + pow(over, 1.2), 1 / 1.2)
            let mapped: Double = start + reach * over / divisor
            #expect(abs(mapped - 1) < 1e-5)
        }
    }

    @Test func continuesALogCurveWithTheSlopeACESccTPublishes() {
        #expect(abs(Log_curve_parameters.acescct.linear_slope.x - 10.540_237_7) < 1e-4)
        #expect(Log_curve_parameters.acescct.has_camera == 1)
    }

    @Test func keepsMiddleGrayOnASigmoidCurve() {
        let curve = Tone_curve_sigmoid_parameters(contrast: 1.5)
        let (gray, white, offset) = (Double(curve.tone_curve.middle_gray), Double(curve.tone_curve.peak), Double(curve.offset))
        func mapped(_ light: Double) -> Double {
            let film: Double = pow((light + offset) / (gray + offset), Double(curve.exponent))
            let paper: Double = pow(gray / white, 1 / Double(curve.skew))
            let share: Double = film / (film + (1 - paper) / paper)
            return white * pow(share, Double(curve.skew))
        }
        #expect(abs(mapped(gray) - gray) < 1e-6)
        #expect(abs(mapped(0) - 0.000152) < 1e-6)
    }
}
