import CoreGraphics
import Foundation
import ImageIO
import Vision

// Culling recommendations: bursts (keep the sharpest frame) and soft photos. Suggestions only;
// nothing is picked, rejected or moved until the user does it. Works for any subject: sharpness
// is measured where the camera focused (EXIF subject area) or, failing that, on the sharpest
// part of the frame, and judged against the other photos rather than an absolute threshold,
// since lens, ISO and subject change what "sharp" measures.

/// What the app suggests for a photo.
public enum Suggestion: String, Codable, CaseIterable, Identifiable, Sendable {
    /// The sharpest frame of a burst.
    case bestOfBurst
    /// Another frame of a burst: the best one is kept.
    case burstReject
    /// Clearly softer than a near-identical shot.
    case soft
    /// Little fine detail anywhere in a detailed scene: motion blur or missed focus (judged on its own).
    case blurry
    /// A prominent face has its eyes closed.
    case eyesClosed
    /// Nothing in the frame is bright (or dark): not a dark background with a lit subject.
    case tooDark, tooBright
    /// macOS classes it as not a photograph: a document, a screenshot, the ground, a lens cap.
    case accidental
    /// A very low image-quality score (e.g. empty sky after the subject left the frame).
    case weak

    public var id: String { rawValue }
    public var isReject: Bool { self != .bestOfBurst }

    public var displayName: String {
        switch self {
        case .bestOfBurst: "Keep"
        case .burstReject: "Burst"
        case .soft: "Soft"
        case .blurry: "Blurry"
        case .eyesClosed: "Eyes closed"
        case .tooDark: "Too dark"
        case .tooBright: "Too bright"
        case .accidental: "Accidental"
        case .weak: "Weak"
        }
    }
}

/// A suggestion with the detail shown on the photo ("Burst · keep DSC_0412").
public struct Recommendation: Codable, Equatable, Sendable {
    public var suggestion: Suggestion
    /// Frames in its burst (1 when it isn't in one).
    public var burstSize: Int
    /// The burst's best frame (for `.burstReject`).
    public var keeper: String?

    public init(suggestion: Suggestion, burstSize: Int = 1, keeper: String? = nil) {
        self.suggestion = suggestion
        self.burstSize = burstSize
        self.keeper = keeper
    }

    public var badge: String { suggestion.displayName }

    public var explanation: String {
        switch suggestion {
        case .bestOfBurst: "Keep: the frame to keep from a burst of \(burstSize)"
        case .burstReject: "Part of a burst of \(burstSize)" + (keeper.map { "; \($0) is sharper" } ?? "")
        case .soft: "Much softer than a near-identical shot"
        case .blurry: "Blurry: little fine detail anywhere (motion blur or missed focus)"
        case .eyesClosed: "Eyes closed"
        case .tooDark: "Too dark: nothing in the frame is bright"
        case .tooBright: "Too bright: nothing in the frame is dark, or most of it is blown out"
        case .accidental: "Doesn't look like a photograph (a document, screenshot or accidental shot)"
        case .weak: "A very low image-quality score"
        }
    }
}

/// What the analysis measures about one shot (from its embedded preview).
public struct ShotAnalysis: Codable, Equatable, Sendable {
    /// Analyses made by an older version lack measurements: analyze again.
    public static let currentVersion = 3

    public var version: Int?
    /// Capture time, to the fraction of a second (bursts are seconds apart).
    public var captureDate: Date?
    /// Detail (variance of the Laplacian) in the focus area; higher is sharper.
    public var sharpness: Double
    /// Vision feature print (archived), to tell a burst from a new scene shot right after.
    public var featurePrint: Data?
    public var exposure: Exposure?
    /// Fine detail kept at full size vs half size, in the most detailed tiles (`Recommender.detail`).
    public var detail: Detail?
    /// Apple's image-quality score, −1…1, and whether it's "utility" (not a photograph).
    public var qualityScore: Float?
    public var isUtility: Bool?
    /// Faces big enough to matter (at least 6% of the frame's width).
    public var faces: [Face]?

    public struct Exposure: Codable, Equatable, Sendable {
        /// Mean brightness, and the 1st and 99th percentiles (0…255).
        public var mean: Double
        public var low: Double
        public var high: Double
        /// Fraction of the frame that is blown out (≥ 250).
        public var blown: Double
        public init(mean: Double, low: Double, high: Double, blown: Double) {
            self.mean = mean; self.low = low; self.high = high; self.blown = blown
        }
    }

    public struct Detail: Codable, Equatable, Sendable {
        /// Detail at full size ÷ detail at half size: a sharp photo has much more at full size
        /// (0.5–1.1 on real shoots); a blurred one barely any (motion-blurred frames: 0.27–0.29).
        public var ratio: Double
        /// How much texture those tiles have at half size: too little (dark or empty frames)
        /// makes the ratio meaningless.
        public var texture: Double
        public init(ratio: Double, texture: Double) { self.ratio = ratio; self.texture = texture }
    }

    public struct Face: Codable, Equatable, Sendable {
        /// Vision's face capture quality, 0…1 (comparable between shots of the same people).
        public var quality: Float?
        public var eyesClosed: Bool
        public init(quality: Float?, eyesClosed: Bool) {
            self.quality = quality; self.eyesClosed = eyesClosed
        }
    }

    public init(captureDate: Date?, sharpness: Double, featurePrint: Data? = nil, exposure: Exposure? = nil,
                detail: Detail? = nil, qualityScore: Float? = nil, isUtility: Bool? = nil, faces: [Face]? = nil) {
        self.version = Self.currentVersion
        self.captureDate = captureDate
        self.sharpness = sharpness
        self.featurePrint = featurePrint
        self.exposure = exposure
        self.detail = detail
        self.qualityScore = qualityScore
        self.isUtility = isUtility
        self.faces = faces
    }

    public var isCurrent: Bool { version == Self.currentVersion }
    var hasClosedEyes: Bool { faces?.contains { $0.eyesClosed } ?? false }

    /// A problem with this shot on its own (not compared with others), most serious first.
    var ownProblem: Suggestion? {
        if hasClosedEyes { return .eyesClosed }
        if let detail, detail.texture >= Recommender.blurTexture, detail.ratio < Recommender.blurRatio { return .blurry }
        if let exposure {
            // A dark background with a lit subject (the moon, a stage) is fine: only flag when
            // nothing at all is bright, and the reverse for bright frames.
            if exposure.mean < Recommender.darkMean && exposure.high < Recommender.darkHighest { return .tooDark }
            if (exposure.mean > Recommender.brightMean && exposure.low > Recommender.brightLowest)
                || exposure.blown > Recommender.blownLimit { return .tooBright }
        }
        if isUtility == true { return .accidental }
        if let qualityScore, qualityScore < Recommender.weakScore { return .weak }
        return nil
    }
}

public enum Recommender {
    /// Shots at most this far apart can be one burst.
    public static let burstGap: TimeInterval = 3
    /// Feature-print distance up to which two shots show the same scene (Vision revision 2
    /// prints: frames of one scene measure about 0.1–0.35, different scenes 0.55 and up).
    public static let similarDistance: Float = 0.45
    /// Distance up to which two shots are near-identical framings of one scene ("twins").
    public static let twinDistance: Float = 0.35
    /// Soft: sharpness below this fraction of its sharpest twin. Only judged against twins, since a
    /// hazy landscape has far less fine detail than a close-up.
    public static let softRatio = 0.5
    /// Too dark: mean brightness under this, and even the brightest 1% under `darkHighest`.
    public static let darkMean = 25.0
    public static let darkHighest = 60.0
    /// Too bright: mean over this with even the darkest 1% over `brightLowest`, or more than
    /// `blownLimit` of the frame blown out.
    public static let brightMean = 230.0
    public static let brightLowest = 190.0
    public static let blownLimit = 0.5
    /// Weak: Apple's quality score (−1…1) below this. On real shoots most photos score 0.4–0.8;
    /// an empty-sky frame scored −0.9.
    public static let weakScore: Float = -0.4
    /// Blurry: full-size ÷ half-size detail below this, in a scene with at least `blurTexture`.
    /// Calibrated on real shoots: two motion-blurred frames 0.27–0.29, sharp photos 0.5–1.1; the
    /// only sharp ones under 0.31 were distant hazy landscapes the photographer had picked (and a
    /// picked photo gets no suggestion).
    public static let blurRatio = 0.30
    public static let blurTexture = 500.0
    /// Eyes count as closed when the eye outline is flatter than this (height ÷ width).
    public static let closedEyeOpenness = 0.1

    public typealias Shot = (id: String, name: String, analysis: ShotAnalysis)

    // MARK: Deciding

    /// Suggestions for shots analyzed together (e.g. a day's photos), by shot id. A burst that
    /// has a shot in `kept` (already picked) keeps that one. `distance(i, j)` compares two shots'
    /// feature prints (nil when unknown: then time alone makes a burst, and nothing is soft).
    public static func recommend(_ shots: [Shot], kept: Set<String> = [],
                                 distance: ((Int, Int) -> Float?)? = nil) -> [String: Recommendation] {
        let distance = distance ?? featurePrintDistances(shots)
        var result: [String: Recommendation] = [:]

        // Soft: much softer than a shot that looks just like it (taken at any time). Only direct
        // look-alikes count: chaining "similar to similar" would compare a landscape with a close-up.
        var sharpestTwin = [Double](repeating: 0, count: shots.count)
        for i in shots.indices {
            for j in shots.indices where j > i {
                guard let d = distance(i, j), d <= twinDistance else { continue }
                // A frame with closed eyes is no alternative, however sharp.
                if !shots[j].analysis.hasClosedEyes { sharpestTwin[i] = max(sharpestTwin[i], shots[j].analysis.sharpness) }
                if !shots[i].analysis.hasClosedEyes { sharpestTwin[j] = max(sharpestTwin[j], shots[i].analysis.sharpness) }
            }
        }
        func isSoft(_ i: Int) -> Bool { shots[i].analysis.sharpness < sharpestTwin[i] * softRatio }

        // Bursts: consecutive shots seconds apart that show the same scene.
        let dated = shots.indices.filter { shots[$0].analysis.captureDate != nil }
            .sorted { shots[$0].analysis.captureDate! < shots[$1].analysis.captureDate! }
        var bursts: [[Int]] = []
        for i in dated {
            if let previous = bursts.last?.last,
               shots[i].analysis.captureDate!.timeIntervalSince(shots[previous].analysis.captureDate!) <= burstGap,
               (distance(previous, i) ?? 0) <= similarDistance {
                bursts[bursts.count - 1].append(i)
            } else {
                bursts.append([i])
            }
        }
        let inBurst = Set(bursts.filter { $0.count > 1 }.flatMap { $0 })

        for burst in bursts where burst.count > 1 {
            let best = burst.first { kept.contains(shots[$0].id) }
                ?? burst.max { keeperScore(shots[$0].analysis) < keeperScore(shots[$1].analysis) }!
            for i in burst {
                if i == best {
                    // The frame to keep, unless even it has a problem (then that's the suggestion).
                    let problem = kept.contains(shots[i].id) ? nil : (isSoft(i) ? .soft : shots[i].analysis.ownProblem)
                    result[shots[i].id] = Recommendation(suggestion: problem ?? .bestOfBurst, burstSize: burst.count)
                } else {
                    result[shots[i].id] = Recommendation(suggestion: .burstReject, burstSize: burst.count, keeper: shots[best].name)
                }
            }
        }
        for i in shots.indices where !inBurst.contains(i) {
            if let problem = isSoft(i) ? .soft : shots[i].analysis.ownProblem {
                result[shots[i].id] = Recommendation(suggestion: problem)
            }
        }
        return result
    }

    /// How good a burst frame is: open eyes first, then sharpness weighted by face quality.
    static func keeperScore(_ shot: ShotAnalysis) -> Double {
        let faceQuality = shot.faces.flatMap { faces -> Double? in
            let values = faces.compactMap(\.quality)
            return values.isEmpty ? nil : Double(values.reduce(0, +)) / Double(values.count)
        } ?? 0.5
        return (shot.hasClosedEyes ? 0 : 1_000_000_000) + shot.sharpness * (0.5 + faceQuality)
    }

    /// Distances between the shots' feature prints (each print unarchived once).
    static func featurePrintDistances(_ shots: [Shot]) -> (Int, Int) -> Float? {
        let prints = shots.map { $0.analysis.featurePrint.flatMap(unarchive) }
        return { i, j in
            guard let a = prints[i], let b = prints[j] else { return nil }
            var distance: Float = 0
            do { try a.computeDistance(&distance, to: b) } catch { return nil }
            return distance
        }
    }

    public static func featurePrintDistance(_ a: ShotAnalysis, _ b: ShotAnalysis) -> Float? {
        featurePrintDistances([("a", "a", a), ("b", "b", b)])(0, 1)
    }

    private static func unarchive(_ data: Data) -> VNFeaturePrintObservation? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: data)
    }

    // MARK: Analyzing

    /// Measures one photo from its embedded preview (a RAW is never decoded). Nil if it can't be read.
    public static func analyze(_ url: URL) -> ShotAnalysis? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let sharpness = focusRegion(in: image, properties: properties).map { sharpness(of: image, in: $0) }
            ?? sharpestTiles(of: image)
        // Blur needs the finest detail: a bigger preview than the rest of the analysis.
        let large: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceThumbnailMaxPixelSize: 3000,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        let detail = CGImageSourceCreateThumbnailAtIndex(source, 0, large as CFDictionary).flatMap(Self.detail)
        let quality = VNCalculateImageAestheticsScoresRequest()
        let faceRequest = VNDetectFaceLandmarksRequest()
        try? VNImageRequestHandler(cgImage: image).perform([quality, faceRequest])
        return ShotAnalysis(captureDate: captureDate(properties),
                            sharpness: sharpness,
                            featurePrint: featurePrint(of: image),
                            exposure: exposure(of: image),
                            detail: detail,
                            qualityScore: quality.results?.first?.overallScore,
                            isUtility: quality.results?.first?.isUtility,
                            faces: faces(faceRequest.results ?? [], in: image))
    }

    /// DateTimeOriginal plus SubSecTimeOriginal (frames of a burst share the second).
    static func captureDate(_ properties: [CFString: Any]) -> Date? {
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        guard let text = exif[kCGImagePropertyExifDateTimeOriginal] as? String else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        guard var date = formatter.date(from: text) else { return nil }
        if let subsec = exif[kCGImagePropertyExifSubsecTimeOriginal] as? String,
           let fraction = Double("0." + subsec.trimmingCharacters(in: .whitespaces)) {
            date += fraction
        }
        return date
    }

    /// Where the camera says it focused (EXIF SubjectArea), in the image's pixels (origin top
    /// left), at least a quarter of the short side; nil if the file doesn't say.
    static func focusRegion(in image: CGImage, properties: [CFString: Any]) -> CGRect? {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let minSide = min(width, height) * 0.25
        // [x, y] (point), [x, y, d] (circle) or [x, y, w, h], in full-image pixels.
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let fullWidth = (exif[kCGImagePropertyExifPixelXDimension] as? CGFloat) ?? (properties[kCGImagePropertyPixelWidth] as? CGFloat)
        guard let area = exif[kCGImagePropertyExifSubjectArea] as? [CGFloat], area.count >= 2,
              let fullWidth, fullWidth > 0 else { return nil }
        let scale = width / fullWidth
        let size: CGSize = switch area.count {
        case 3: CGSize(width: area[2] * scale, height: area[2] * scale)
        case 4...: CGSize(width: area[2] * scale, height: area[3] * scale)
        default: .zero
        }
        var rect = CGRect(x: area[0] * scale - size.width / 2, y: area[1] * scale - size.height / 2,
                          width: size.width, height: size.height)
        if rect.width < minSide { rect = rect.insetBy(dx: (rect.width - minSide) / 2, dy: 0) }
        if rect.height < minSide { rect = rect.insetBy(dx: 0, dy: (rect.height - minSide) / 2) }
        rect = rect.intersection(bounds)
        return rect.isEmpty ? nil : rect
    }

    /// Sharpness of the sharpest part of the frame: the mean of the best `count` tiles of a 6×4
    /// grid. Something in focus anywhere (a subject, or a landscape's foreground) scores high; a
    /// missed or shaken frame has no sharp tile. Sky and other smooth areas don't count against it.
    static func sharpestTiles(of image: CGImage, count: Int = 3) -> Double {
        let columns = 6, rows = 4
        let tileWidth = CGFloat(image.width) / CGFloat(columns), tileHeight = CGFloat(image.height) / CGFloat(rows)
        var scores: [Double] = []
        for row in 0..<rows {
            for column in 0..<columns {
                let tile = CGRect(x: CGFloat(column) * tileWidth, y: CGFloat(row) * tileHeight,
                                  width: tileWidth, height: tileHeight)
                scores.append(sharpness(of: image, in: tile))
            }
        }
        let best = scores.sorted(by: >).prefix(count)
        return best.isEmpty ? 0 : best.reduce(0, +) / Double(best.count)
    }

    /// Variance of the Laplacian of the region in grayscale: high when edges are crisp.
    static func sharpness(of image: CGImage, in region: CGRect) -> Double {
        // A fixed working size, so photos of different sizes compare fairly.
        let longSide = 512.0
        let scale = min(1, longSide / Double(max(region.width, region.height)))
        return laplacianVariance(of: image, in: region, width: Int(region.width * scale), height: Int(region.height * scale))
    }

    /// Variance of the Laplacian of `region`, drawn in grayscale at `width` × `height`.
    static func laplacianVariance(of image: CGImage, in region: CGRect, width: Int, height: Int) -> Double {
        guard let cropped = image.cropping(to: region.integral) else { return 0 }
        let w = max(3, width), h = max(3, height)
        var pixels = [UInt8](repeating: 0, count: w * h)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return 0 }
        var sum = 0.0, sumSquares = 0.0
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let i = y * w + x
                let value = 4 * Double(pixels[i]) - Double(pixels[i - 1]) - Double(pixels[i + 1])
                    - Double(pixels[i - w]) - Double(pixels[i + w])
                sum += value
                sumSquares += value * value
            }
        }
        let count = Double((w - 2) * (h - 2))
        return sumSquares / count - (sum / count) * (sum / count)
    }

    /// How much finer the detail is at full size than at half size, in the 3 most detailed tiles of
    /// a 6×4 grid. Doesn't depend on how busy the scene is (leaves and gravel stay "detailed" when
    /// blurred, but lose nothing more when halved), so it catches blur without a comparison shot.
    static func detail(of image: CGImage) -> ShotAnalysis.Detail? {
        let columns = 6, rows = 4
        let tileWidth = CGFloat(image.width) / CGFloat(columns), tileHeight = CGFloat(image.height) / CGFloat(rows)
        var tiles: [(full: Double, half: Double)] = []
        for row in 0..<rows {
            for column in 0..<columns {
                let rect = CGRect(x: CGFloat(column) * tileWidth, y: CGFloat(row) * tileHeight, width: tileWidth, height: tileHeight)
                let w = Int(tileWidth), h = Int(tileHeight)
                guard w >= 8, h >= 8 else { return nil }
                tiles.append((laplacianVariance(of: image, in: rect, width: w, height: h),
                              laplacianVariance(of: image, in: rect, width: w / 2, height: h / 2)))
            }
        }
        let best = tiles.sorted { $0.half > $1.half }.prefix(3)
        guard !best.isEmpty else { return nil }
        let ratio = best.map { $0.full / max($0.half, 1) }.reduce(0, +) / Double(best.count)
        let texture = best.map(\.half).reduce(0, +) / Double(best.count)
        return ShotAnalysis.Detail(ratio: ratio, texture: texture)
    }

    /// Brightness statistics of the whole frame.
    static func exposure(of image: CGImage) -> ShotAnalysis.Exposure? {
        let w = 256, h = max(1, Int(Double(image.height) * 256 / Double(max(image.width, 1))))
        var pixels = [UInt8](repeating: 0, count: w * h)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        var histogram = [Int](repeating: 0, count: 256)
        for value in pixels { histogram[Int(value)] += 1 }
        let count = Double(pixels.count)
        func percentile(_ p: Double) -> Double {
            var seen = 0
            for (value, n) in histogram.enumerated() {
                seen += n
                if Double(seen) >= p * count { return Double(value) }
            }
            return 255
        }
        let mean = histogram.enumerated().reduce(0.0) { $0 + Double($1.offset * $1.element) } / count
        let blown = Double(histogram[250...].reduce(0, +)) / count
        return ShotAnalysis.Exposure(mean: mean, low: percentile(0.01), high: percentile(0.99), blown: blown)
    }

    /// Faces at least 6% of the frame wide, with Vision's capture quality and whether both eyes
    /// look closed (eye outline flatter than `closedEyeOpenness`).
    static func faces(_ observations: [VNFaceObservation], in image: CGImage) -> [ShotAnalysis.Face] {
        let prominent = observations.filter { $0.boundingBox.width >= 0.06 }
        guard !prominent.isEmpty else { return [] }
        let qualityRequest = VNDetectFaceCaptureQualityRequest()
        qualityRequest.inputFaceObservations = prominent
        try? VNImageRequestHandler(cgImage: image).perform([qualityRequest])
        let qualities = qualityRequest.results ?? []
        func openness(_ region: VNFaceLandmarkRegion2D?) -> Double? {
            guard let points = region?.normalizedPoints, points.count >= 4 else { return nil }
            let xs = points.map(\.x), ys = points.map(\.y)
            let width = (xs.max()! - xs.min()!), height = (ys.max()! - ys.min()!)
            return width > 0 ? Double(height / width) : nil
        }
        return prominent.enumerated().map { index, face in
            let left = openness(face.landmarks?.leftEye), right = openness(face.landmarks?.rightEye)
            let closed = (left.map { $0 < closedEyeOpenness } ?? false) && (right.map { $0 < closedEyeOpenness } ?? false)
            let quality = index < qualities.count ? qualities[index].faceCaptureQuality : nil
            return ShotAnalysis.Face(quality: quality, eyesClosed: closed)
        }
    }

    static func featurePrint(of image: CGImage) -> Data? {
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision2
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil,
              let observation = request.results?.first else { return nil }
        return try? NSKeyedArchiver.archivedData(withRootObject: observation, requiringSecureCoding: true)
    }
}

// MARK: - Cache

/// This Mac's analyses and suggestions, in one JSON file in the caches folder. Not in the data
/// folder: it can always be recomputed, and keeping it local means synced Macs never conflict over
/// it. Analyses are keyed by file name, size and modification date, so they survive culling moves;
/// suggestions by path (`RecommendationStore.key`), and follow the app's own moves.
public struct RecommendationStore: Sendable {
    public struct Contents: Codable, Sendable {
        public var analyses: [String: ShotAnalysis] = [:]
        public var recommendations: [String: Recommendation] = [:]
        public init() {}
    }

    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// `~/Library/Caches/PhotoOrganizer/Recommendations.json` (inside the container when sandboxed).
    public static var standard: RecommendationStore {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return RecommendationStore(fileURL: caches.appendingPathComponent("PhotoOrganizer/Recommendations.json"))
    }

    public func load() -> Contents {
        guard let data = try? Data(contentsOf: fileURL) else { return Contents() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return (try? decoder.decode(Contents.self, from: data)) ?? Contents()
    }

    public func save(_ contents: Contents) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(contents).write(to: fileURL, options: .atomic)
    }

    /// The key a photo's suggestion is stored under.
    public static func key(_ url: URL) -> String {
        url.standardizedFileURL.path.lowercased()
    }

    /// The key an analysis is stored under: the same file, wherever culling moved it.
    public static func identity(of url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let modified = values.contentModificationDate else { return nil }
        return "\(url.lastPathComponent.lowercased())|\(size)|\(Int(modified.timeIntervalSince1970))"
    }
}
