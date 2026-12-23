internal import CoreFoundation
internal import CoreGraphics
internal import CoreText
internal import DarwinExports
internal import DarwinExportsABI
internal import Foundation
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

private func recognitionResponse<Response: Decodable>(
    to options: String, for image: CGImage, from recognize: (CGImage, Span<UInt8>, UnsafeMutablePointer<CFString?>) -> RecognitionStatus
) throws -> Response {
    var result: CFString?
    let bytes = Array(options.utf8) + [0xFF]
    let status = unsafe recognize(image, bytes.span.extracting(droppingLast: 1), &result)
    #expect(status == RecognitionStatus.ready)
    let json = try #require(result) as String
    return try JSONDecoder().decode(Response.self, from: Data(json.utf8))
}

// --- [FIXTURES] ------------------------------------------------------------------------

private struct DocumentResult: Decodable {
    struct Container: Decodable {
        struct Text: Decodable { let transcript: String }

        let text: Text
    }

    let documents: [Container]
}

private struct Transcript: Decodable { let text: String }

private func renderTextImage(_ text: String, height: Int = 160) throws -> CGImage {
    let width = 640
    let space = CGColorSpaceCreateDeviceRGB()
    let maybeContext = unsafe CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue))
    let context = try #require(maybeContext)
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let font = CTFontCreateWithName("Helvetica" as CFString, 48, nil)
    let attributes: [NSAttributedString.Key: Any] = [
        kCTFontAttributeName as NSAttributedString.Key: font, kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(red: 0, green: 0, blue: 0, alpha: 1)
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    context.textPosition = CGPoint(x: 32, y: 60)
    CTLineDraw(line, context)
    return try #require(context.makeImage())
}

// --- [TESTS] ---------------------------------------------------------------------------

struct TextRecognitionTests {
    @Test func recognizesSmallTextWithinTheCountedBuffer() throws {
        let image = try renderTextImage("RASM 2026", height: 1600)
        let document: DocumentResult = try unsafe recognitionResponse(to: #"{"languages":["en-US"],"words":["RASM"]}"#, for: image, from: DarwinExportsABI.recognizeDocument)
        #expect(document.documents.contains { $0.text.transcript.contains("RASM") })
    }

    @Test(arguments: ["Accurate", "Fast"]) func recognizesRenderedText(level: String) throws {
        let image = try renderTextImage("RASM 2026")
        let transcripts: [Transcript] = try unsafe recognitionResponse(to: #"{"languages":["en-US"],"words":["RASM"],"level":"\#(level)"}"#, for: image, from: DarwinExportsABI.recognizeText)
        #expect(transcripts.contains { $0.text.contains("RASM") })
    }
}
