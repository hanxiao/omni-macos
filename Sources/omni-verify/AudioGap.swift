import Foundation
#if canImport(OmniKit)
import OmniKit
#endif

/// `omni-verify audiogap <model> <bed dir>`: the modality gap for speech, as `gapdump` measures it
/// for pictures (roadmap.md, "Is there a modality gap"). For each of the eval bed's spoken queries
/// (tag audio), its recording against the recording's own transcript embedded as a document: the
/// ratio of the two scores is what a text query's relevant recording is lifted by
/// (VectorStore.mediaScale). The transcripts are the bed's spec (bed.json), the recordings the
/// bed's files, embedded as the indexer embeds a recording under a minute.
enum AudioGap {
    static func run(_ args: [String]) async throws {
        guard args.count >= 2 else { print("usage: audiogap <model> <bed dir>"); return }
        let bed = URL(fileURLWithPath: args[1])
        let engine = try await OmniEngine.loadValidated(modelDir: URL(fileURLWithPath: args[0]), keepVision: false, keepAudio: true)
        let spec = try JSONSerialization.jsonObject(with: Data(contentsOf: bed.appendingPathComponent("bed.json"))) as? [String: Any] ?? [:]
        var transcript: [String: String] = [:]
        for s in spec["speech"] as? [[String: Any]] ?? [] {
            if let p = s["path"] as? String, let t = s["text"] as? String { transcript[p] = t }
        }
        func dot(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }
        var audio: [Float] = [], text: [Float] = [], ratios: [Float] = []
        for q in spec["queries"] as? [[String: Any]] ?? [] where q["tag"] as? String == "audio" {
            guard let ask = q["q"] as? String, let path = (q["expect"] as? [String])?.first, let t = transcript[path],
                  let a = engine.embedAudio(bed.appendingPathComponent("tree").appendingPathComponent(path)) else { continue }
            let qv = engine.embedText(ask, as: .query)
            let sa = dot(qv, a), st = dot(qv, engine.embedText(t, as: .passage))
            audio.append(sa); text.append(st); ratios.append(sa / st)
            print(String(format: "%-44@ recording %.3f  transcript %.3f  ratio %.3f", ask as NSString, sa, st, sa / st))
        }
        func median(_ x: [Float]) -> Float { let s = x.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }
        print(String(format: "audiogap: %d queries, recording %.3f, transcript %.3f (medians), ratio of medians %.3f, median ratio %.3f",
                     audio.count, median(audio), median(text), median(audio) / max(median(text), 1e-6), median(ratios)))
    }
}
