import SwiftUI

/// The mole on the About panel digs when it is clicked: earth first, then files, more with every click of a row, and on the
/// tenth everything at once. Ten, because five clicks switch developer mode (AppModel.logoClicked) and ten switch it back.
struct MoleDig {
    static let finale = 10
    static let gravity = 520.0, life = 1.7

    struct Clod { let born: Date, vx: Double, vy: Double, spin: Double, size: Double, thing: Int? }
    private(set) var clods: [Clod] = []

    /// What is down there, besides earth.
    static let things: [(symbol: String, color: Color)] = [
        ("photo.fill", .blue), ("music.note", .pink), ("film.fill", .purple), ("doc.text.fill", .gray), ("tablecells.fill", .green),
        ("doc.richtext.fill", .red), ("waveform", .orange), ("cup.and.saucer.fill", .brown)]

    /// The `n`th click of a row.
    mutating func click(_ n: Int) {
        let now = Date(), nth = (n - 1) % Self.finale + 1, all = nth == Self.finale
        clods.removeAll { now.timeIntervalSince($0.born) > Self.life }
        for i in 0 ..< (all ? 180 : 4 + 3 * nth) {
            let wide = all ? 170.0 : 70 + 9 * Double(nth)
            clods.append(Clod(born: now + (all ? 1.4 * Double(i) / 180 : .random(in: 0 ... 0.05)),
                              vx: .random(in: -wide ... wide), vy: -.random(in: 120 ... (all ? 260 : 170 + 8 * Double(nth))),
                              spin: .random(in: -7 ... 7), size: .random(in: 0.7 ... 1.25),
                              thing: nth > 1 && i % 5 < 2 ? .random(in: Self.things.indices) : nil))
        }
    }
    mutating func clear() { clods = [] }
}

/// The clods in the air, all over the panel; nothing is drawn while there are none.
struct MoleDigView: View {
    let dig: MoleDig
    let hole: CGPoint

    var body: some View {
        TimelineView(.animation(paused: dig.clods.isEmpty)) { frame in
            Canvas { g, _ in
                for c in dig.clods {
                    let t = frame.date.timeIntervalSince(c.born)
                    guard t > 0, t < MoleDig.life else { continue }
                    var g = g
                    g.translateBy(x: hole.x + c.vx * t, y: hole.y + c.vy * t + MoleDig.gravity * t * t / 2)
                    g.rotate(by: .radians(c.spin * t))
                    g.scaleBy(x: c.size, y: c.size)
                    g.opacity = min(1, (MoleDig.life - t) * 4)
                    if let thing = c.thing, let s = g.resolveSymbol(id: thing) {
                        g.draw(s, at: .zero)
                    } else {
                        g.fill(Path(roundedRect: CGRect(x: -3, y: -2.5, width: 6, height: 5), cornerRadius: 2),
                               with: .color(Color(red: 0.42, green: 0.29, blue: 0.21)))
                    }
                }
            } symbols: {
                ForEach(MoleDig.things.indices, id: \.self) { i in
                    Image(systemName: MoleDig.things[i].symbol).font(.system(size: 17)).foregroundStyle(MoleDig.things[i].color).tag(i)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension View {
    /// The mole's jump: down, up, and once round on the last click of a row.
    func hop(_ row: Int, trigger: Int) -> some View {
        let nth = Double((row - 1) % MoleDig.finale + 1), all = Int(nth) == MoleDig.finale
        return keyframeAnimator(initialValue: Hop(), trigger: trigger) { v, h in
            v.scaleEffect(x: 2 - h.tall, y: h.tall, anchor: .bottom).rotationEffect(.degrees(h.turn)).offset(y: h.up)
        } keyframes: { _ in
            KeyframeTrack(\.tall) {
                CubicKeyframe(0.86, duration: 0.07)
                CubicKeyframe(1.08, duration: 0.12)
                SpringKeyframe(1, duration: 0.5, spring: .bouncy)
            }
            KeyframeTrack(\.up) {
                CubicKeyframe(0, duration: 0.07)
                CubicKeyframe(all ? -26 : -4 - nth, duration: all ? 0.3 : 0.14)
                SpringKeyframe(0, duration: 0.5, spring: .bouncy)
            }
            KeyframeTrack(\.turn) {
                LinearKeyframe(0, duration: 0.07)
                CubicKeyframe(all ? 360 : 0, duration: 0.55)
            }
        }
    }

    /// The ring that runs through the panel from the hole.
    func ripple(_ row: Int, from hole: CGPoint, trigger: Int) -> some View {
        let nth = (row - 1) % MoleDig.finale + 1, height = nth == MoleDig.finale ? 11.0 : 1.5 + 0.6 * Double(nth), long = 1.3
        return keyframeAnimator(initialValue: 0.0, trigger: trigger) { v, t in
            v.layerEffect(ShaderLibrary.ripple(.float2(hole), .float(t), .float(height)),
                          maxSampleOffset: CGSize(width: height, height: height), isEnabled: t > 0 && t < long)
        } keyframes: { _ in
            MoveKeyframe(0)
            LinearKeyframe(long, duration: long)
        }
    }
}

private struct Hop { var tall = 1.0, up = 0.0, turn = 0.0 }
