import Accelerate
import FluidAudio
import Foundation

/// Channel-whitened 128-d PLDA features plus L2-normalized 256-d WeSpeaker embedding for a turn span.
public struct LiveTurnFeatures: Sendable, Equatable {
    public let rho: [Double]
    public let psi: [Double]
    public let unitEmbedding: [Double]

    public init(rho: [Double], psi: [Double], unitEmbedding: [Double]? = nil) {
        self.rho = rho
        self.psi = psi
        if let u = unitEmbedding, !u.isEmpty {
            self.unitEmbedding = Self.l2Normalize(u)
        } else {
            self.unitEmbedding = Self.l2Normalize(rho)
        }
    }

    static func l2Normalize(_ v: [Double]) -> [Double] {
        var normSq = 0.0
        for x in v { normSq += x * x }
        guard normSq > 1e-18 else { return v }
        let inv = 1.0 / normSq.squareRoot()
        return v.map { $0 * inv }
    }
}

/// Abstracts turn-span feature extraction so `LiveVoiceClusterer` can run against FluidAudio's
/// `OfflineDiarizerManager.embedSpans` + `PLDATransform` in production and synthetic vectors in tests.
public protocol LiveTurnEmbedder: Sendable {
    func embedTurns(samples: [Float], spans: [Range<Int>]) async throws -> [LiveTurnFeatures]
}

/// Production turn embedder backed by FluidAudio's 256-d WeSpeaker `embedSpans` + 128-d `PLDATransform`.
public actor PLDASpanEmbedder: LiveTurnEmbedder {
    private var manager: OfflineDiarizerManager?
    private var plda: PLDATransform?
    private var psi: [Double] = []

    public init() {}

    public func unload() {
        manager = nil
        plda = nil
        psi = []
    }

    /// Computes a single duration-weighted 128-d PLDA `rho` vector from clean `(startSeconds, endSeconds)` spans.
    public func embedSpeakerRho(samples: [Float], spans: [(Double, Double)]) async throws -> [Float]? {
        var sampleRanges: [Range<Int>] = []
        var durations: [Double] = []
        var total = 0.0
        for (a, b) in spans where total < 45.0 {
            let s0 = max(0, min(samples.count, Int((a * 16_000).rounded())))
            let s1 = max(s0, min(samples.count, Int((min(b, a + 12.0) * 16_000).rounded())))
            let dur = Double(s1 - s0) / 16_000.0
            guard dur >= 1.2 else { continue }
            sampleRanges.append(s0..<s1)
            durations.append(dur)
            total += dur
        }
        guard !sampleRanges.isEmpty else { return nil }
        let feats = try await embedTurns(samples: samples, spans: sampleRanges)
        guard feats.count == durations.count, let dim = feats.first?.rho.count, dim > 0 else { return nil }
        var sum = [Double](repeating: 0, count: dim)
        var weightSum = 0.0
        for (f, w) in zip(feats, durations) where f.rho.count == dim {
            weightSum += w
            for d in 0..<dim { sum[d] += f.rho[d] * w }
        }
        guard weightSum > 0 else { return nil }
        let inv = 1.0 / weightSum
        return sum.map { Float($0 * inv) }
    }

    private func ensureLoaded() async throws -> (OfflineDiarizerManager, PLDATransform, [Double]) {
        if let manager, let plda { return (manager, plda, psi) }
        var cfg = OfflineDiarizerConfig.default
        cfg.embedding.batchSize = 16
        let models = try await OfflineDiarizerModels.load()
        let mgr = OfflineDiarizerManager(config: cfg)
        mgr.initialize(models: models)
        let transform = PLDATransform(pldaRhoModel: models.pldaRhoModel, psi: models.pldaPsi)
        self.manager = mgr
        self.plda = transform
        self.psi = models.pldaPsi
        return (mgr, transform, models.pldaPsi)
    }

    public func embedTurns(samples: [Float], spans: [Range<Int>]) async throws -> [LiveTurnFeatures] {
        guard !spans.isEmpty else { return [] }
        let (mgr, transform, psiVec) = try await ensureLoaded()

        var packed: [Float] = []
        var packedRanges: [Range<TimeInterval>] = []
        packed.reserveCapacity(spans.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) })
        var cursor = 0
        for r in spans {
            let lo = max(0, min(samples.count, r.lowerBound))
            let hi = max(lo, min(samples.count, r.upperBound))
            let len = hi - lo
            packed.append(contentsOf: samples[lo..<hi])
            let t0 = Double(cursor) / 16_000.0
            let t1 = Double(cursor + len) / 16_000.0
            packedRanges.append(t0..<t1)
            cursor += len
        }
        guard !packed.isEmpty else { return [] }
        let raw256 = try await mgr.embedSpans(
            audioSource: ArrayAudioSampleSource(samples: packed),
            spans: packedRanges
        )
        let rhos = try await transform.transform(raw256)
        return zip(rhos, raw256).map { rho, emb in
            LiveTurnFeatures(rho: rho, psi: psiVec, unitEmbedding: emb.map(Double.init))
        }
    }
}

/// Online centroid-linkage AHC + Variational Bayes PLDA (`VBx`) sub-clusterer layered on `Sortformer v2.1`.
///
/// How the two layers cooperate:
/// 1. `Sortformer v2.1` resolves rapid overlaps and shared-room conference mics (splitting 3 people
///    sharing one room mic where speaker embeddings see identical room acoustics). On `.system`,
///    distinct raw Sortformer slots are never merged into each other.
/// 2. When remote speakers take polite non-overlapping turns separated by pauses (or when a call has
///    more than 4 speakers), Sortformer reuses raw `slot 0`. `LiveVoiceClusterer` splits raw segments
///    at internal `>= 200 ms` silence pauses, extracts 256-d WeSpeaker + 128-d PLDA `rho` features,
///    warm-starts `VBx` from centroid-linkage AHC (matching pyannote community-1), and anchors clusters
///    to a persistent per-slot ID pool so live speaker IDs (`sys-1`, `sys-2`, ...) stay monotonic and stable.
public final class LiveVoiceClusterer {
    public struct AtomicSpan: Sendable, Equatable {
        public let rawSlot: Int
        public let startSample: Int
        public let endSample: Int
        public let cleanStartSample: Int
        public let cleanEndSample: Int
        public var cleanDurationSeconds: Double { Double(cleanEndSample - cleanStartSample) / 16_000.0 }
    }

    struct ClusterSummary {
        let outputSlot: Int
        let rawSlot: Int
        var meanRho: [Double]
        var psi: [Double]
        var turnCount: Double
        var totalSeconds: Double
    }

    struct CachedTurn {
        let id: Int
        let rawSlot: Int
        let cleanStart: Int
        let cleanEnd: Int
        let durationSeconds: Double
        let features: LiveTurnFeatures
        var assignedSlot: Int?
    }

    public static let frameSamples = 320  // 20 ms at 16 kHz
    public static let minEmbedSeconds: Double = 1.4
    public static let maxTurnEmbedSeconds: Double = 8.0
    public static let minSubClusterSeconds: Double = 2.5
    public static let minSubClusterPi: Double = 0.04
    public static let micMergeLLRThreshold: Double = 6.0

    private var frameRMS: [Float] = []
    private var clusters: [ClusterSummary] = []
    private var nextOutputSlot = 0
    private var nextTurnID = 0
    private var rawSlotOutputPool: [Int: [Int]] = [:]
    private var outputSlotPrototype: [Int: [Double]] = [:]
    private var cachedTurnsByRawSlot: [Int: [CachedTurn]] = [:]

    public init() {}

    public func reset() {
        frameRMS = []
        clusters = []
        nextOutputSlot = 0
        nextTurnID = 0
        rawSlotOutputPool = [:]
        outputSlotPrototype = [:]
        cachedTurnsByRawSlot = [:]
    }

    /// Exact conjugate Gaussian PLDA predictive log-likelihood ratio:
    /// `log p(x | cluster, same speaker) - log p(x | new speaker)` in nats.
    public static func predictiveLLR(
        query x: [Double],
        clusterMean yBar: [Double],
        effectiveCount n: Double,
        psi: [Double]
    ) -> Double {
        guard x.count == yBar.count, x.count == psi.count, !x.isEmpty else { return -Double.infinity }
        var sum = 0.0
        let nClamped = max(n, 1e-6)
        for d in x.indices {
            let p = max(psi[d], 0.0)
            guard p > 1e-12 else { continue }
            let vDiff = 1.0 + p
            let denom = 1.0 + nClamped * p
            let mu = (nClamped * p / denom) * yBar[d]
            let vSame = (1.0 + (nClamped + 1.0) * p) / denom
            let diff = x[d] - mu
            sum += log(vDiff / vSame) + (x[d] * x[d]) / vDiff - (diff * diff) / vSame
        }
        return 0.5 * sum
    }

    private func updateFrameRMS(samples: [Float], limit: Int) {
        let targetFrames = limit / Self.frameSamples
        guard targetFrames > frameRMS.count else { return }
        let startFrame = frameRMS.count
        frameRMS.reserveCapacity(targetFrames)
        let invLen = 1.0 / Float(Self.frameSamples)
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for f in startFrame..<targetFrames {
                var sumSq: Float = 0
                vDSP_svesq(base.advanced(by: f * Self.frameSamples), 1, &sumSq, vDSP_Length(Self.frameSamples))
                frameRMS.append((sumSq * invLen).squareRoot())
            }
        }
    }

    public func project(
        rawSegments: [LiveLineBuilder.Segment],
        streamSamples: [Float],
        availableSamples: Int? = nil,
        origin: Double,
        stream: StreamKind = .system
    ) -> [LiveLineBuilder.Segment] {
        guard !rawSegments.isEmpty else { return [] }
        let sampleLimit = min(streamSamples.count, availableSamples ?? streamSamples.count)
        guard sampleLimit > 0 else { return rawSegments }
        updateFrameRMS(samples: streamSamples, limit: sampleLimit)
        let sorted = rawSegments.sorted { $0.start != $1.start ? $0.start < $1.start : $0.slot < $1.slot }
        let atoms = Self.buildAtomicSpans(from: sorted, frameRMS: frameRMS, origin: origin, totalSamples: sampleLimit)
        return mapAtomsToSegments(
            atoms: atoms,
            origin: origin,
            settledBeforeSample: max(0, sampleLimit - 16_000),
            stream: stream
        )
    }

    public func refine(
        rawSegments: [LiveLineBuilder.Segment],
        streamSamples: [Float],
        availableSamples: Int? = nil,
        origin: Double,
        settledBeforeSample: Int,
        stream: StreamKind = .system,
        embedder: any LiveTurnEmbedder
    ) async -> [LiveLineBuilder.Segment] {
        guard !rawSegments.isEmpty else { return [] }
        let sampleLimit = min(streamSamples.count, availableSamples ?? streamSamples.count)
        guard sampleLimit > 0 else { return rawSegments }

        updateFrameRMS(samples: streamSamples, limit: sampleLimit)
        let sorted = rawSegments.sorted { $0.start != $1.start ? $0.start < $1.start : $0.slot < $1.slot }
        let atoms = Self.buildAtomicSpans(from: sorted, frameRMS: frameRMS, origin: origin, totalSamples: sampleLimit)

        let minSamples = Int(Self.minEmbedSeconds * 16_000)
        let maxSamples = Int(Self.maxTurnEmbedSeconds * 16_000)

        var uncachedAtoms: [(AtomicSpan, Range<Int>)] = []
        for atom in atoms where atom.endSample <= settledBeforeSample && (atom.cleanEndSample - atom.cleanStartSample) >= minSamples {
            let capEnd = min(atom.cleanEndSample, atom.cleanStartSample + maxSamples)
            guard capEnd - atom.cleanStartSample >= minSamples else { continue }
            if matchingCachedTurnIndex(rawSlot: atom.rawSlot, start: atom.cleanStartSample, end: capEnd) == nil {
                uncachedAtoms.append((atom, atom.cleanStartSample..<capEnd))
            }
        }

        var dirtyRawSlots = Set<Int>()
        if !uncachedAtoms.isEmpty,
           let extracted = try? await embedder.embedTurns(samples: streamSamples, spans: uncachedAtoms.map(\.1)),
           extracted.count == uncachedAtoms.count {
            for ((atom, range), feat) in zip(uncachedAtoms, extracted) where !feat.rho.isEmpty {
                let tid = nextTurnID
                nextTurnID += 1
                let entry = CachedTurn(
                    id: tid,
                    rawSlot: atom.rawSlot,
                    cleanStart: range.lowerBound,
                    cleanEnd: range.upperBound,
                    durationSeconds: Double(range.upperBound - range.lowerBound) / 16_000.0,
                    features: feat,
                    assignedSlot: nil
                )
                cachedTurnsByRawSlot[atom.rawSlot, default: []].append(entry)
                dirtyRawSlots.insert(atom.rawSlot)
            }
        }

        let substantialRawSlots = cachedTurnsByRawSlot.values.filter { list in
            list.count >= 2 && list.reduce(0.0) { $0 + $1.durationSeconds } >= 10.0
        }.count

        if !dirtyRawSlots.isEmpty {
            for rawSlot in cachedTurnsByRawSlot.keys.sorted() {
                reclusterRawSlot(rawSlot, stream: stream, substantialRawSlots: substantialRawSlots)
            }
        }

        return mapAtomsToSegments(
            atoms: atoms,
            origin: origin,
            settledBeforeSample: settledBeforeSample,
            stream: stream
        )
    }

    // MARK: - Per-Slot AHC + VBx Sub-Clustering & Persistent Slot Pool

    private func allocateLowestUnusedSlot(excluding reserved: Set<Int> = []) -> Int {
        var inUse = reserved
        for c in clusters { inUse.insert(c.outputSlot) }
        var candidate = 0
        while inUse.contains(candidate) { candidate += 1 }
        if candidate >= nextOutputSlot { nextOutputSlot = candidate + 1 }
        return candidate
    }

    private func ensurePrimaryOutputSlot(for rawSlot: Int) -> Int {
        if let first = rawSlotOutputPool[rawSlot]?.first { return first }
        let otherPrimaries = Set(rawSlotOutputPool.values.compactMap(\.first))
        let s = allocateLowestUnusedSlot(excluding: otherPrimaries)
        rawSlotOutputPool[rawSlot] = [s]
        return s
    }

    private func reclusterRawSlot(_ rawSlot: Int, stream: StreamKind, substantialRawSlots: Int) {
        guard var turns = cachedTurnsByRawSlot[rawSlot], !turns.isEmpty else { return }
        let primaryOut = ensurePrimaryOutputSlot(for: rawSlot)

        if turns.count == 1 {
            turns[0].assignedSlot = primaryOut
            outputSlotPrototype[primaryOut] = turns[0].features.unitEmbedding
            cachedTurnsByRawSlot[rawSlot] = turns
            rebuildClusterSummaries(for: rawSlot, turns: turns)
            return
        }

        let ahcThreshold: Double
        let fa: Double
        let fb: Double
        if stream == .mic {
            ahcThreshold = 0.72; fa = 0.10; fb = 0.85
        } else if substantialRawSlots >= 2 {
            ahcThreshold = 0.68; fa = 0.14; fb = 0.75
        } else {
            ahcThreshold = 0.58; fa = 0.30; fb = 0.22
        }

        let unitVecs = turns.map(\.features.unitEmbedding)
        let initialClusters = Self.centroidLinkageAHC(unitVectors: unitVecs, threshold: ahcThreshold)
        let psi = turns[0].features.psi
        let rhos = turns.map(\.features.rho)
        let vbx = Self.runVBx(rhos: rhos, psi: psi, initialClusters: initialClusters, fa: fa, fb: fb)

        var secsByCluster: [Int: Double] = [:]
        var bestGammaCluster = [Int](repeating: 0, count: turns.count)
        for t in turns.indices {
            let bestC = vbx.gamma[t].enumerated().max(by: { $0.element < $1.element })?.offset ?? 0
            bestGammaCluster[t] = bestC
            secsByCluster[bestC, default: 0] += turns[t].durationSeconds
        }

        var keptClusters = Set(
            (0..<vbx.pi.count).filter { c in
                vbx.pi[c] >= Self.minSubClusterPi && (secsByCluster[c] ?? 0) >= Self.minSubClusterSeconds
            }
        )
        if keptClusters.isEmpty {
            let largest = secsByCluster.max(by: { $0.value < $1.value })?.key ?? 0
            keptClusters.insert(largest)
        }

        var finalLocalCluster = [Int](repeating: 0, count: turns.count)
        for t in turns.indices {
            let c = bestGammaCluster[t]
            if keptClusters.contains(c) {
                finalLocalCluster[t] = c
            } else {
                let bestKept = keptClusters.max { a, b in vbx.gamma[t][a] < vbx.gamma[t][b] } ?? c
                finalLocalCluster[t] = bestKept
            }
        }

        var firstIdxByCluster: [Int: Int] = [:]
        for t in turns.indices where firstIdxByCluster[finalLocalCluster[t]] == nil {
            firstIdxByCluster[finalLocalCluster[t]] = t
        }
        let activeLocal = Array(Set(finalLocalCluster)).sorted {
            (firstIdxByCluster[$0] ?? Int.max) < (firstIdxByCluster[$1] ?? Int.max)
        }

        // Compute unit-embedding prototype for each active local cluster.
        var localPrototype: [Int: [Double]] = [:]
        for lc in activeLocal {
            let dim = unitVecs[0].count
            var sum = [Double](repeating: 0, count: dim)
            for t in turns.indices where finalLocalCluster[t] == lc {
                let w = turns[t].durationSeconds
                for d in 0..<dim { sum[d] += unitVecs[t][d] * w }
            }
            localPrototype[lc] = LiveTurnFeatures.l2Normalize(sum)
        }

        // 1. Match active local clusters to persistent pool slots by historical turn overlap first.
        var pool = rawSlotOutputPool[rawSlot] ?? [primaryOut]
        var overlap: [(local: Int, outSlot: Int, sec: Double)] = []
        for lc in activeLocal {
            for os in pool {
                var s = 0.0
                for t in turns.indices where finalLocalCluster[t] == lc && turns[t].assignedSlot == os {
                    s += turns[t].durationSeconds
                }
                if s > 0 { overlap.append((lc, os, s)) }
            }
        }
        overlap.sort { $0.sec != $1.sec ? $0.sec > $1.sec : $0.outSlot < $1.outSlot }

        var localToOutput: [Int: Int] = [:]
        var usedOutput = Set<Int>()
        if activeLocal.count == 1 {
            localToOutput[activeLocal[0]] = primaryOut
            usedOutput.insert(primaryOut)
        } else {
            for pair in overlap where localToOutput[pair.local] == nil && !usedOutput.contains(pair.outSlot) {
                localToOutput[pair.local] = pair.outSlot
                usedOutput.insert(pair.outSlot)
            }
        }

        // 2. Reuse any free slot already in this rawSlot's persistent pool (closest prototype first)
        // before allocating a brand-new `nextOutputSlot`, preventing slot-ID inflation.
        for lc in activeLocal where localToOutput[lc] == nil {
            let unusedPool = pool.filter { !usedOutput.contains($0) }
            if let proto = localPrototype[lc], !unusedPool.isEmpty {
                let chosen = unusedPool.max { a, b in
                    let simA = outputSlotPrototype[a].map { Self.dot(proto, $0) } ?? (a == primaryOut ? 0.0 : -1.0)
                    let simB = outputSlotPrototype[b].map { Self.dot(proto, $0) } ?? (b == primaryOut ? 0.0 : -1.0)
                    return simA != simB ? simA < simB : a > b
                }!
                localToOutput[lc] = chosen
                usedOutput.insert(chosen)
            } else {
                let allPooled = Set(rawSlotOutputPool.values.joined()).union(usedOutput)
                let fresh = allocateLowestUnusedSlot(excluding: allPooled)
                pool.append(fresh)
                localToOutput[lc] = fresh
                usedOutput.insert(fresh)
            }
        }
        // Keep primary slot first, followed only by currently active sub-slots so retired early trials
        // release their IDs for later Sortformer tracks (`S0..S3` instead of `S12`).
        rawSlotOutputPool[rawSlot] = [primaryOut] + usedOutput.filter { $0 != primaryOut }.sorted()

        for (lc, os) in localToOutput {
            if let proto = localPrototype[lc] { outputSlotPrototype[os] = proto }
        }
        for t in turns.indices {
            turns[t].assignedSlot = localToOutput[finalLocalCluster[t]] ?? primaryOut
        }
        cachedTurnsByRawSlot[rawSlot] = turns
        rebuildClusterSummaries(for: rawSlot, turns: turns)
    }

    private static func dot(_ a: [Double], _ b: [Double]) -> Double {
        guard a.count == b.count else { return -1.0 }
        var s = 0.0
        for i in a.indices { s += a[i] * b[i] }
        return s
    }

    private func rebuildClusterSummaries(for rawSlot: Int, turns: [CachedTurn]) {
        clusters.removeAll { $0.rawSlot == rawSlot }
        var grouped: [Int: [CachedTurn]] = [:]
        for t in turns {
            guard let s = t.assignedSlot else { continue }
            grouped[s, default: []].append(t)
        }
        for (outSlot, list) in grouped.sorted(by: { $0.key < $1.key }) {
            let dim = list[0].features.rho.count
            var weighted = [Double](repeating: 0, count: dim)
            var totalSec = 0.0
            for item in list where item.features.rho.count == dim {
                let w = item.durationSeconds
                totalSec += w
                for d in 0..<dim { weighted[d] += item.features.rho[d] * w }
            }
            let inv = 1.0 / max(totalSec, 1e-6)
            let meanRho = weighted.map { $0 * inv }
            clusters.append(
                ClusterSummary(
                    outputSlot: outSlot,
                    rawSlot: rawSlot,
                    meanRho: meanRho,
                    psi: list[0].features.psi,
                    turnCount: Double(list.count),
                    totalSeconds: totalSec
                )
            )
        }
    }

    // MARK: - Centroid-Linkage AHC & VBx

    /// Exact centroid-linkage agglomerative clustering on unit-normalized vectors, stopping at Euclidean
    /// cut distance `threshold` (pyannote `centroid` linkage parity).
    static func centroidLinkageAHC(unitVectors: [[Double]], threshold: Double, minClusters: Int = 1) -> [Int] {
        let n = unitVectors.count
        guard n > 1, let dim = unitVectors.first?.count, dim > 0 else {
            return Array(repeating: 0, count: n)
        }
        let maxDistSq = threshold * threshold
        let floorCount = max(1, min(minClusters, n))
        var active = Array(0..<n)
        var centroids = unitVectors
        var counts = [Double](repeating: 1.0, count: n)
        var members = (0..<n).map { [$0] }

        while active.count > floorCount {
            var bestI = 0
            var bestJ = 1
            var bestDistSq = Double.greatestFiniteMagnitude
            for ii in 0..<active.count {
                let ci = centroids[active[ii]]
                for jj in (ii + 1)..<active.count {
                    let cj = centroids[active[jj]]
                    var dSq = 0.0
                    for d in 0..<dim {
                        let diff = ci[d] - cj[d]
                        dSq += diff * diff
                    }
                    if dSq < bestDistSq {
                        bestDistSq = dSq
                        bestI = ii
                        bestJ = jj
                    }
                }
            }
            if bestDistSq > maxDistSq { break }
            let a = active[bestI]
            let b = active[bestJ]
            let wa = counts[a]
            let wb = counts[b]
            let inv = 1.0 / (wa + wb)
            for d in 0..<dim {
                centroids[a][d] = (centroids[a][d] * wa + centroids[b][d] * wb) * inv
            }
            counts[a] = wa + wb
            members[a].append(contentsOf: members[b])
            active.remove(at: bestJ)
        }

        var assignments = [Int](repeating: 0, count: n)
        for (clusterIdx, root) in active.enumerated() {
            for item in members[root] { assignments[item] = clusterIdx }
        }
        return assignments
    }

    /// BUT Speech@FIT Variational Bayes PLDA (`VBx`) warm-started from `initialClusters`.
    static func runVBx(
        rhos: [[Double]],
        psi: [Double],
        initialClusters: [Int],
        fa: Double,
        fb: Double,
        initSmoothing: Double = 7.0,
        maxIterations: Int = 20
    ) -> (gamma: [[Double]], pi: [Double]) {
        let n = rhos.count
        guard n > 0, let dim = rhos.first?.count, dim > 0, psi.count == dim else {
            return ([], [])
        }
        let k = max(1, (initialClusters.max() ?? 0) + 1)
        if k == 1 {
            return (Array(repeating: [1.0], count: n), [1.0])
        }

        let phi = psi.map { max($0, 1e-12) }
        let sqrtPhi = phi.map { $0.squareRoot() }
        let scaled: [[Double]] = rhos.map { vec in zip(vec, sqrtPhi).map(*) }

        var gamma = Array(repeating: Array(repeating: 0.0, count: k), count: n)
        let smoothExp = exp(initSmoothing)
        let denomInit = smoothExp + Double(k - 1)
        for i in 0..<n {
            let bestS = max(0, min(initialClusters[i], k - 1))
            for s in 0..<k {
                gamma[i][s] = (s == bestS ? smoothExp : 1.0) / denomInit
            }
        }

        let logConst = Double(dim) * log(2.0 * Double.pi)
        let gTerm: [Double] = rhos.map { vec in
            let sumSq = vec.reduce(0.0) { $0 + $1 * $1 }
            return -0.5 * (sumSq + logConst)
        }

        var pi = [Double](repeating: 1.0 / Double(k), count: k)
        let ratio = fa / fb
        var prevElbo = -Double.greatestFiniteMagnitude

        var invL = Array(repeating: [Double](repeating: 0, count: dim), count: k)
        var alpha = Array(repeating: [Double](repeating: 0, count: dim), count: k)
        var phiOffset = [Double](repeating: 0, count: k)

        for iter in 0..<maxIterations {
            var gammaSum = [Double](repeating: 0, count: k)
            for t in 0..<n {
                for s in 0..<k { gammaSum[s] += gamma[t][s] }
            }

            for s in 0..<k {
                let w = ratio * gammaSum[s]
                var pTerm = 0.0
                for d in 0..<dim {
                    let il = 1.0 / max(1.0 + w * phi[d], 1e-12)
                    invL[s][d] = il
                    var acc = 0.0
                    for t in 0..<n { acc += gamma[t][s] * scaled[t][d] }
                    let al = ratio * il * acc
                    alpha[s][d] = al
                    pTerm += phi[d] * (al * al + il)
                }
                phiOffset[s] = -0.5 * pTerm
            }

            let logPi = pi.map { log(max($0, 1e-8)) }
            var logLikelihood = 0.0
            var nextGammaSum = [Double](repeating: 0, count: k)

            for t in 0..<n {
                var row = [Double](repeating: 0, count: k)
                var rowMax = -Double.greatestFiniteMagnitude
                let rt = scaled[t]
                let gt = gTerm[t]
                for s in 0..<k {
                    var dot = 0.0
                    let als = alpha[s]
                    for d in 0..<dim { dot += rt[d] * als[d] }
                    let lp = fa * (dot + phiOffset[s] + gt) + logPi[s]
                    row[s] = lp
                    if lp > rowMax { rowMax = lp }
                }
                var sumExp = 0.0
                for s in 0..<k {
                    let e = exp(row[s] - rowMax)
                    row[s] = e
                    sumExp += e
                }
                if sumExp > 0 && sumExp.isFinite {
                    let inv = 1.0 / sumExp
                    for s in 0..<k {
                        let g = row[s] * inv
                        gamma[t][s] = g
                        nextGammaSum[s] += g
                    }
                    logLikelihood += rowMax + log(sumExp)
                } else {
                    let u = 1.0 / Double(k)
                    for s in 0..<k {
                        gamma[t][s] = u
                        nextGammaSum[s] += u
                    }
                    logLikelihood += rowMax
                }
            }

            let invN = 1.0 / Double(n)
            for s in 0..<k { pi[s] = nextGammaSum[s] * invN }

            var reg = 0.0
            for s in 0..<k {
                for d in 0..<dim {
                    let il = invL[s][d]
                    let al = alpha[s][d]
                    reg += log(il) - il - al * al + 1.0
                }
            }
            let elbo = logLikelihood + fb * 0.5 * reg
            if iter > 0 && abs(elbo - prevElbo) < 1e-4 { break }
            prevElbo = elbo
        }

        return (gamma, pi)
    }

    // MARK: - Segment Projection & Solo-Mic Echo Deduplication

    private func mapAtomsToSegments(
        atoms: [AtomicSpan],
        origin: Double,
        settledBeforeSample: Int,
        stream: StreamKind
    ) -> [LiveLineBuilder.Segment] {
        let micRemap = stream == .mic ? computeSoloMicRemap() : [:]
        var rawTotalSamples: [Int: Int] = [:]
        for a in atoms { rawTotalSamples[a.rawSlot, default: 0] += max(0, a.endSample - a.startSample) }

        return atoms.map { atom in
            let assigned = resolveAtomSlot(
                atom: atom,
                rawSlotTotalSamples: rawTotalSamples[atom.rawSlot] ?? 0,
                settledBeforeSample: settledBeforeSample
            )
            let finalSlot = micRemap[assigned] ?? assigned
            return LiveLineBuilder.Segment(
                slot: finalSlot,
                start: origin + Double(atom.startSample) / 16_000.0,
                end: origin + Double(atom.endSample) / 16_000.0
            )
        }
    }

    private func matchingCachedTurnIndex(rawSlot: Int, start: Int, end: Int) -> Int? {
        guard let list = cachedTurnsByRawSlot[rawSlot] else { return nil }
        let len = max(1, end - start)
        for i in list.indices.reversed() {
            let c = list[i]
            if c.cleanEnd < start - 32_000 { break }
            let ov = min(end, c.cleanEnd) - max(start, c.cleanStart)
            if ov > 0 {
                let minLen = max(1, min(len, c.cleanEnd - c.cleanStart))
                if Double(ov) / Double(minLen) >= 0.70 { return i }
            }
        }
        return nil
    }

    public func clusterDiagnostics() -> String {
        guard clusters.count >= 2 else { return "" }
        var pairs: [String] = []
        let arr = Array(clusters.sorted { $0.totalSeconds > $1.totalSeconds }.prefix(6))
        for i in arr.indices {
            for j in (i + 1)..<arr.count {
                let llr = Self.predictiveLLR(
                    query: arr[j].meanRho,
                    clusterMean: arr[i].meanRho,
                    effectiveCount: min(arr[i].turnCount, 8.0),
                    psi: arr[i].psi
                )
                pairs.append(String(format: "S%d/S%d=%.1f", arr[i].outputSlot, arr[j].outputSlot, llr))
            }
        }
        return pairs.joined(separator: " ")
    }

    /// Active PLDA centroids per output slot (after solo-mic remapping when `stream == .mic`), for live voice recognition.
    public func activeClusterRhos(stream: StreamKind) -> [(outputSlot: Int, totalSeconds: Double, rho: [Float])] {
        let remap = stream == .mic ? computeSoloMicRemap() : [:]
        var grouped: [Int: (sec: Double, weighted: [Double])] = [:]
        for c in clusters where !c.meanRho.isEmpty {
            let slot = remap[c.outputSlot] ?? c.outputSlot
            if var prev = grouped[slot], prev.weighted.count == c.meanRho.count {
                prev.sec += c.totalSeconds
                for d in prev.weighted.indices { prev.weighted[d] += c.meanRho[d] * c.totalSeconds }
                grouped[slot] = prev
            } else {
                grouped[slot] = (c.totalSeconds, c.meanRho.map { $0 * c.totalSeconds })
            }
        }
        return grouped.keys.sorted().compactMap { slot in
            guard let g = grouped[slot], g.sec > 0 else { return nil }
            let inv = 1.0 / g.sec
            return (slot, g.sec, g.weighted.map { Float($0 * inv) })
        }
    }

    private func computeSoloMicRemap() -> [Int: Int] {
        guard let primary = clusters.max(by: { $0.totalSeconds < $1.totalSeconds }),
              primary.totalSeconds >= 5.0 else { return [:] }

        var remap: [Int: Int] = [:]
        for c in clusters where c.outputSlot != primary.outputSlot && c.rawSlot != primary.rawSlot {
            guard c.totalSeconds < primary.totalSeconds * 0.25 else { continue }
            let llr = Self.predictiveLLR(
                query: c.meanRho,
                clusterMean: primary.meanRho,
                effectiveCount: min(primary.turnCount, 8.0),
                psi: primary.psi
            )
            if llr >= Self.micMergeLLRThreshold {
                remap[c.outputSlot] = primary.outputSlot
            }
        }
        return remap
    }

    private func resolveAtomSlot(
        atom: AtomicSpan,
        rawSlotTotalSamples: Int,
        settledBeforeSample: Int
    ) -> Int {
        if let list = cachedTurnsByRawSlot[atom.rawSlot], !list.isEmpty {
            var bestOverlap = 0
            var bestAssigned: Int?
            for c in list {
                let ov = min(atom.endSample, c.cleanEnd) - max(atom.startSample, c.cleanStart)
                if ov > bestOverlap, let slot = c.assignedSlot {
                    bestOverlap = ov
                    bestAssigned = slot
                }
            }
            if let s = bestAssigned { return s }

            var nearestSlot: Int?
            var bestDist = Int.max
            for c in list {
                guard let slot = c.assignedSlot else { continue }
                let dist = atom.startSample >= c.cleanEnd
                    ? atom.startSample - c.cleanEnd
                    : (c.cleanStart >= atom.endSample ? c.cleanStart - atom.endSample : 0)
                if dist < bestDist {
                    bestDist = dist
                    nearestSlot = slot
                }
            }
            if let s = nearestSlot { return s }
        }

        if let existing = rawSlotOutputPool[atom.rawSlot]?.first { return existing }
        if let first = clusters.first(where: { $0.rawSlot == atom.rawSlot }) { return first.outputSlot }

        if atom.endSample < settledBeforeSample,
           rawSlotTotalSamples < Int(Self.minEmbedSeconds * 16_000),
           !clusters.isEmpty {
            var nearestSlot: Int?
            var bestDist = Int.max
            for c in cachedTurnsByRawSlot.values.joined() {
                guard let slot = c.assignedSlot else { continue }
                let dist = atom.startSample >= c.cleanEnd
                    ? atom.startSample - c.cleanEnd
                    : (c.cleanStart >= atom.endSample ? c.cleanStart - atom.endSample : 0)
                if dist < bestDist {
                    bestDist = dist
                    nearestSlot = slot
                }
            }
            if let s = nearestSlot { return s }
        }

        let unseenOffset = Set(clusters.map(\.rawSlot)).contains(atom.rawSlot) ? 0 : atom.rawSlot
        return clusters.isEmpty ? atom.rawSlot : nextOutputSlot + max(0, unseenOffset)
    }

    // MARK: - Fast Frame-RMS Pause Splitting & Tiling

    public static func buildAtomicSpans(
        from sorted: [LiveLineBuilder.Segment],
        frameRMS: [Float],
        origin: Double,
        totalSamples: Int
    ) -> [AtomicSpan] {
        guard totalSamples > 0 else { return [] }

        var rawBySlot: [Int: [(Int, Int)]] = [:]
        for seg in sorted where seg.slot >= 0 {
            let s0 = max(0, min(totalSamples, Int(((seg.start - origin) * 16_000).rounded())))
            let s1 = max(s0, min(totalSamples, Int(((seg.end - origin) * 16_000).rounded())))
            guard s1 > s0 else { continue }
            if var list = rawBySlot[seg.slot], let last = list.last, s0 - last.1 <= 1_280 {
                list[list.count - 1].1 = max(last.1, s1)
                rawBySlot[seg.slot] = list
            } else {
                rawBySlot[seg.slot, default: []].append((s0, s1))
            }
        }

        var splitBySlot: [Int: [(Int, Int)]] = [:]
        for (slot, spans) in rawBySlot {
            var pieces: [(Int, Int)] = []
            for (s0, s1) in spans {
                for (p0, p1) in splitAtAcousticPauses(frameRMS: frameRMS, start: s0, end: s1) {
                    pieces.append(contentsOf: tileLongSpan(frameRMS: frameRMS, start: p0, end: p1))
                }
            }
            splitBySlot[slot] = pieces
        }

        var out: [AtomicSpan] = []
        for (slot, pieces) in splitBySlot {
            let others = splitBySlot.filter { $0.key != slot }.flatMap(\.value)
            for (a, b) in pieces {
                let (ca, cb) = longestNonOverlappingSlice(start: a, end: b, others: others)
                out.append(
                    AtomicSpan(
                        rawSlot: slot,
                        startSample: a,
                        endSample: b,
                        cleanStartSample: ca,
                        cleanEndSample: cb
                    )
                )
            }
        }
        return out.sorted { $0.startSample != $1.startSample ? $0.startSample < $1.startSample : $0.rawSlot < $1.rawSlot }
    }

    static func splitAtAcousticPauses(frameRMS: [Float], start: Int, end: Int) -> [(Int, Int)] {
        let minSideSamples = Int(0.9 * 16_000)
        guard end - start >= minSideSamples * 2 + 3_200 else { return [(start, end)] }
        let quietRMS: Float = 0.005  // ~ -46 dBFS
        let minQuietFrames = 10      // 200 ms

        let startF = start / frameSamples
        let endF = min(frameRMS.count, end / frameSamples)
        guard endF - startF > minQuietFrames else { return [(start, end)] }

        var pieces: [(Int, Int)] = []
        var curStart = start
        var f = startF
        while f < endF {
            if frameRMS[f] >= quietRMS {
                f += 1
                continue
            }
            let runStart = f
            while f < endF && frameRMS[f] < quietRMS { f += 1 }
            if f - runStart >= minQuietFrames {
                let pauseStartSample = runStart * frameSamples
                let pauseEndSample = f * frameSamples
                let leftEnd = min(end, pauseStartSample + 640)
                let rightStart = max(leftEnd, pauseEndSample - 640)
                if leftEnd - curStart >= minSideSamples && end - rightStart >= minSideSamples {
                    pieces.append((curStart, leftEnd))
                    curStart = rightStart
                }
            }
        }
        pieces.append((curStart, end))
        return pieces
    }

    static func tileLongSpan(frameRMS: [Float], start: Int, end: Int) -> [(Int, Int)] {
        let maxTile = Int(6.5 * 16_000)
        guard end - start > maxTile else { return [(start, end)] }
        let minStep = Int(4.0 * 16_000)
        let maxStep = Int(5.8 * 16_000)
        let minTail = Int(1.5 * 16_000)

        var out: [(Int, Int)] = []
        var cur = start
        while end - cur > maxTile {
            let searchLoF = (cur + minStep) / frameSamples
            let searchHiF = min(frameRMS.count, min(cur + maxStep, end - minTail) / frameSamples)
            var bestCut = cur + Int(5.0 * 16_000)
            if searchHiF > searchLoF {
                var minRms = Float.greatestFiniteMagnitude
                for f in searchLoF..<searchHiF {
                    if frameRMS[f] < minRms {
                        minRms = frameRMS[f]
                        bestCut = f * frameSamples + frameSamples / 2
                    }
                }
            }
            out.append((cur, bestCut))
            cur = bestCut
        }
        if cur < end { out.append((cur, end)) }
        return out
    }

    private static func longestNonOverlappingSlice(
        start: Int,
        end: Int,
        others: [(Int, Int)]
    ) -> (Int, Int) {
        var slices: [(Int, Int)] = [(start, end)]
        for (oa, ob) in others where oa < end && ob > start {
            slices = slices.flatMap { (ca, cb) -> [(Int, Int)] in
                if ob <= ca || oa >= cb { return [(ca, cb)] }
                var parts: [(Int, Int)] = []
                if oa > ca { parts.append((ca, oa)) }
                if ob < cb { parts.append((ob, cb)) }
                return parts
            }
        }
        return slices.max { ($0.1 - $0.0) < ($1.1 - $1.0) } ?? (start, start)
    }
}
