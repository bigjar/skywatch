import Foundation
import AppKit

enum SoundCueKind {
    case tick
    case confirm
    case interrupt
    case done
}

@MainActor
final class SoundCues {
    var enabled: Bool = true

    func play(_ kind: SoundCueKind) {
        guard enabled else { return }
        let name: String
        let vol: Float
        switch kind {
        case .tick:
            name = "Tink"
            vol = 0.22
        case .confirm:
            name = "Purr"
            vol = 0.45
        case .interrupt:
            name = "Pop"
            vol = 0.35
        case .done:
            name = "Glass"
            vol = 0.28
        }
        if let snd = NSSound(named: NSSound.Name(name)) {
            snd.volume = vol
            snd.play()
        }
    }
}
