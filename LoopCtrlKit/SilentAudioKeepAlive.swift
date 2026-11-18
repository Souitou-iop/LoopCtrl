import AVFoundation
import Foundation
import os

/// Keeps the process alive while the remote service runs.
///
/// iOS suspends an app with only `UIBackgroundModes: continuous`; the XCTest
/// background assertion disappears with Automation Mode. A silent, looping
/// audio session is the remaining practical keep-alive for a sideloaded
/// utility. It is deliberately inaudible (`volume = 0`) and mixes with other
/// audio.
final class SilentAudioKeepAlive {
    static let shared = SilentAudioKeepAlive()

    private static let log = Logger(subsystem: "top.ebato.loopctrl", category: "keepalive")
    private let queue = DispatchQueue(label: "loopctrl.silent-audio")
    private var player: AVAudioPlayer?
    private var observer: NSObjectProtocol?

    private init() {}

    func start() {
        queue.sync {
            guard player == nil else { return }
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try session.setActive(true)
                let player = try AVAudioPlayer(data: Self.silentWAV())
                player.numberOfLoops = -1
                player.volume = 0
                player.prepareToPlay()
                guard player.play() else {
                    throw NSError(domain: "LoopCtrlAudio", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "AVAudioPlayer.play() returned false"])
                }
                self.player = player
                if observer == nil {
                    observer = NotificationCenter.default.addObserver(
                        forName: AVAudioSession.interruptionNotification,
                        object: session, queue: nil
                    ) { [weak self] note in
                        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                              AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
                        self?.queue.async {
                            try? session.setActive(true)
                            self?.player?.play()
                        }
                    }
                }
                Self.log.info("silent audio keep-alive started")
            } catch {
                Self.log.info("silent audio keep-alive failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func stop() {
        queue.sync {
            player?.stop()
            player = nil
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    /// One second of 8 kHz, 16-bit mono silence with a WAV header.
    private static func silentWAV() -> Data {
        let sampleRate: UInt32 = 8_000
        let channels: UInt16 = 1
        let bits: UInt16 = 16
        let frames = sampleRate
        let dataSize = frames * UInt32(channels) * UInt32(bits / 8)
        var data = Data()
        func le32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func le16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        le32(36 + dataSize)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        le32(16)
        le16(1)
        le16(channels)
        le32(sampleRate)
        le32(sampleRate * UInt32(channels) * UInt32(bits / 8))
        le16(channels * bits / 8)
        le16(bits)
        data.append(contentsOf: Array("data".utf8))
        le32(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}
