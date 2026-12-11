internal import AsyncAlgorithms
internal import CoreGraphics
internal import Encoding
package import Foundation
@unsafe @preconcurrency internal import ScreenCaptureKit

// --- [MODELS] --------------------------------------------------------------------------

extension Recording {
    // --- [KEY_FRAME]

    package struct KeyFrame: Encodable, Sendable {
        @TaggedEncodable
        enum Marker: Sendable {
            case step(index: Int, at: Date)
            case event(InstanceEvent)

            var at: Date {
                switch self {
                    case .event(let event): event.at
                    case .step(_, let at): at
                }
            }
        }

        private enum Arrival: Sendable {
            case drawn(CaptureStreamDelegate.Frame)
            case marked(Marker)
        }

        private enum CodingKeys: CodingKey {
            case at, changed, markers
        }

        private struct SelectionState: Sendable {
            var kept: [KeyFrame]
            var pending: (image: CGImage, at: Date, changed: CGRect)?

            consuming func appendingMarker(_ marker: Marker) -> Self {
                let index = kept.lastIndex { frame in frame.at <= marker.at } ?? kept.startIndex
                let next = kept[index].markers.firstIndex { previous in previous.at > marker.at } ?? kept[index].markers.endIndex
                kept[index].markers.insert(marker, at: next)
                return self
            }

            consuming func flushing(screenshotBase: Capture, limit: KeyFrameLimit) -> Self {
                guard let completed = pending, let last = kept.indices.last else { return self }
                guard !completed.changed.isNull, !completed.changed.isEmpty else { return Self(kept: kept, pending: nil) }
                let split = kept[last].markers.firstIndex { marker in marker.at >= completed.at } ?? kept[last].markers.endIndex
                let retained = Array(kept[last].markers[..<split])
                let following = Array(kept[last].markers[split...])
                let screenshot = Capture(
                    image: completed.image,
                    frame: screenshotBase.frame,
                    windows: screenshotBase.windows,
                    backingStore: false,
                    document: screenshotBase.document,
                    activation: nil,
                    recognized: nil,
                )
                kept[last].markers = retained
                kept.append(KeyFrame(at: completed.at, changed: completed.changed, screenshot: screenshot, markers: following))
                pending = nil
                guard kept.count > limit.rawValue else { return self }
                if limit.rawValue == 1 {
                    let dropped = kept.removeFirst()
                    kept[0].markers = dropped.markers + kept[0].markers
                    return self
                }
                let areas = kept.map { frame in frame.changed.map { rect in rect.width * rect.height } ?? 0 }
                guard let dropped = kept.indices.dropFirst().dropLast().min(by: { first, second in areas[first] < areas[second] }) else {
                    return self
                }
                let merged = kept.remove(at: dropped)
                kept[dropped - 1].markers += merged.markers
                kept[dropped].changed = [merged.changed, kept[dropped].changed].compactMap(\.self).reduce(CGRect.null) { joint, region in joint.union(region) }
                return self
            }

            consuming func applying(_ arrival: Arrival, screenshotBase: Capture, limit: KeyFrameLimit) -> Self {
                switch arrival {
                    case .marked(let marker):
                        return appendingMarker(marker)
                    case .drawn(let frame):
                        let changed = frame.dirty.reduce(pending?.changed ?? CGRect.null) { joint, region in joint.union(region) }
                        pending =
                            if frame.status == .complete, let image = frame.image {
                                (image, frame.at, changed)
                            } else {
                                pending.map { held in (held.image, held.at, changed) }
                            }
                        return frame.status == .idle ? flushing(screenshotBase: screenshotBase, limit: limit) : self
                }
            }
        }

        let at: Date
        var changed: CGRect?
        var screenshot: Capture
        var markers: [Marker]

        init(at: Date, changed: CGRect?, screenshot: Capture, markers: [Marker] = []) {
            self.at = at
            self.changed = changed
            self.screenshot = screenshot
            self.markers = markers
        }

        package func encode(to encoder: any Encoder) throws {
            try screenshot.encode(to: encoder)
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(at, forKey: .at)
            try fields.encodeIfPresent(changed, forKey: .changed)
            try fields.encode(markers, forKey: .markers)
        }

        static func select(
            from start: Self,
            frames: AsyncStream<CaptureStreamDelegate.Frame>,
            markers: some AsyncSequence<Marker, Never> & Sendable,
            limit: KeyFrameLimit,
        ) async -> [Self] {
            let arrivals = merge(frames.map(Arrival.drawn), markers.map(Arrival.marked))
            let state = await arrivals.reduce(SelectionState(kept: [start], pending: nil)) { state, arrival in
                state.applying(arrival, screenshotBase: start.screenshot, limit: limit)
            }
            let shown = state.flushing(screenshotBase: start.screenshot, limit: limit).kept.suffix(limit.rawValue)
            return shown.indices.map { index in
                let frame = shown[index]
                let changed: CGRect? = index == shown.startIndex ? nil : frame.changed
                let shot = frame.screenshot
                let cropped: Capture? = (index < shown.endIndex - 1 ? changed : nil).flatMap { change in
                    guard shot.image.width > 0, shot.image.height > 0, shot.frame.width > 0, shot.frame.height > 0 else { return nil }
                    let scale = CGAffineTransform(scaleX: CGFloat(shot.image.width) / shot.frame.width, y: CGFloat(shot.image.height) / shot.frame.height)
                    let whole = CGRect(x: 0, y: 0, width: shot.image.width, height: shot.image.height)
                    let pixels = change.offsetBy(dx: -shot.frame.minX, dy: -shot.frame.minY).applying(scale).integral.intersection(whole)
                    return pixels.isEmpty
                        ? nil
                        : shot.image.cropping(to: pixels).map { image in
                            let area = pixels.applying(scale.inverted()).offsetBy(dx: shot.frame.minX, dy: shot.frame.minY)
                            return Capture(image: image, frame: area, windows: shot.windows, backingStore: false, document: shot.document, activation: nil, recognized: nil)
                        }
                }
                return Self(at: frame.at, changed: changed, screenshot: cropped ?? shot, markers: frame.markers)
            }
        }
    }
}
