import Foundation

/// What the sender has to put back when it stops. It is saved to ~/.dualaudio/state while the sender runs, so that
/// when the sender dies without cleaning up (crash, kill -9, a failed start) the next `on`, `off` or menu start can
/// still give the MacBook its own sound back instead of leaving the silent BlackHole as the output.
struct RestoreState: Equatable {
    var previousOutputUID: String
    var blackHoleVolume: Float
    var speakersVolume: Float

    init(previousOutputUID: String, blackHoleVolume: Float, speakersVolume: Float) {
        self.previousOutputUID = previousOutputUID
        self.blackHoleVolume = blackHoleVolume
        self.speakersVolume = speakersVolume
    }

    var text: String {
        "previous_output_uid=\(previousOutputUID)\nblackhole_volume=\(blackHoleVolume)\nspeakers_volume=\(speakersVolume)\n"
    }

    /// Nil unless every field is present and sane, so a damaged file never changes the system.
    init?(text: String) {
        var fields: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let kv = line.split(separator: "=", maxSplits: 1)
            if kv.count == 2 { fields[String(kv[0])] = String(kv[1]) }
        }
        guard let uid = fields["previous_output_uid"], !uid.isEmpty,
              let bh = fields["blackhole_volume"].flatMap(Float.init), (0...1).contains(bh),
              let sp = fields["speakers_volume"].flatMap(Float.init), (0...1).contains(sp) else { return nil }
        self.init(previousOutputUID: uid, blackHoleVolume: bh, speakersVolume: sp)
    }
}
