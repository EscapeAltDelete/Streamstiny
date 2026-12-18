"""Apply checksum-verified audio fixes to the pinned KSPlayer checkout."""
import hashlib
from pathlib import Path
import stat

path = Path("build/SourcePackages/checkouts/KSPlayer/Sources/KSPlayer/MEPlayer/MEPlayerItem.swift")
original_hash = "c6225d164fb6ec37efd5a724896db1166eb574dfc7af0ca0c7b6ba911cee32ee"
patched_hash = "78c695abc74d2b2782f3fcfd80b75fce85d0e75437daaa3e8480c51db50d89db"
original = """        if index != first.trackID {
            first.isEnabled = false
            assetTracks.first { $0.mediaType == .audio && $0.trackID == index }?.isEnabled = true
        }"""
replacement = """        guard index >= 0, index != first.trackID,
              let replacement = assetTracks.first(where: { $0.mediaType == .audio && $0.trackID == index }) else {
            return
        }
        replacement.isEnabled = true
        first.isEnabled = false"""

def apply(path, original_hash, patched_hash, replacements):
    assert path.resolve().is_relative_to(Path.cwd().resolve()), "Checkout must be inside the build workspace"
    source = path.read_text(encoding="utf-8")
    digest = hashlib.sha256(source.encode()).hexdigest()
    if digest == patched_hash:
        print(f"Verified fixes already applied: {path.name}")
        return
    assert digest == original_hash, "Unexpected KSPlayer source; review the pinned dependency before building"
    for original, replacement in replacements:
        assert source.count(original) == 1, "Expected exactly one source block"
        source = source.replace(original, replacement)
    assert hashlib.sha256(source.encode()).hexdigest() == patched_hash
    path.chmod(path.stat().st_mode | stat.S_IWUSR)
    path.write_text(source, encoding="utf-8", newline="\n")
    print(f"Applied verified fixes: {path.name}")


apply(path, original_hash, patched_hash, [(original, replacement)])

# The header can contain a provisional layout/rate. The engine primes itself
# from decoded PCM when KSPlayer marks the queues playable.
apply(path.with_name("KSMEPlayer.swift"),
      "a80729b7bdb5c46eda68523a9833ee66d41e6cfdb626bcb97bb7b92b50c7b272",
      "12f9a9c0c1f8912c2181a3e35524896cc2e3bc790f0a6346d4d37b8c14a0f66e",
      [("            if let audioDescriptor {",
        "            if let audioDescriptor, !(audioOutput is AudioEnginePlayer) {")])

# Keep streams with incomplete headers available for probing without asking
# Core Media to interpret an invalid audio stream description.
apply(path.with_name("FFmpegAssetTrack.swift"),
      "5371a40a89bf365845ccddcdefb37f9667face5d4ebb30d33a0f1443e00c116e",
      "70f28e0755dd3695eb0890d2c9a7a22fabd9e299b6407c601948a1a7ca9036fa",
      [("            audioDescriptor = AudioDescriptor(codecpar: codecpar)",
        """            guard codecpar.ch_layout.nb_channels >= 0 else { return nil }
            audioDescriptor = AudioDescriptor(codecpar: codecpar)"""),
       ("            _ = CMAudioFormatDescriptionCreate(",
        """            if channelsPerFrame > 0, codecpar.sample_rate > 0 {
                _ = CMAudioFormatDescriptionCreate("""),
       ("            if let name = av_get_sample_fmt_name(sampleFormat) {",
        """            }
            if let name = av_get_sample_fmt_name(sampleFormat) {""")])

# Skip incomplete PCM frames without failing the track. Wait for a real frame
# before allocating the converter, and never initialize a failed allocation.
apply(path.with_name("FFmpegDecode.swift"),
      "009c3b677d56acfeb2d78eb7614e448c1e9df57370d2b65ec2593827cedea435",
      "448dcea62027eb0e1aa93ad6f37c0ba362b490a9903d44ed5b04a084b5d18844",
      [("                        var frame = try frameChange.change(avframe: avframe)",
        """                        if packet.assetTrack.mediaType == .audio {
                            guard avframe.pointee.sample_rate > 0, avframe.pointee.ch_layout.nb_channels > 0,
                                  avframe.pointee.nb_samples > 0 else { return }
                        }
                        var frame = try frameChange.change(avframe: avframe)""")])

apply(path.with_name("Resample.swift"),
      "5946ee515124f73a039de33b1fefb967fd87f992d38b319f5a11b20e6107b27a",
      "29a91c43700626348313357544e134365ee4b49b8f889b7d89f43238fddd0dbc",
      [("        _ = setup(descriptor: descriptor)\n", ""),
       ("        var result = swr_alloc_set_opts2", """        guard descriptor.sampleRate > 0, descriptor.channel.nb_channels > 0,
              descriptor.audioFormat.sampleRate.isFinite, descriptor.audioFormat.sampleRate > 0,
              descriptor.audioFormat.channelCount > 0 else { return false }
        let result = swr_alloc_set_opts2"""),
       ("""        result = swr_init(swrContext)
        if result < 0 {""",
        """        if result < 0 || swrContext == nil || swr_init(swrContext) < 0 {"""),
       ("""        if !(descriptor == avframe.pointee) || outChannel != descriptor.outChannel {
            let newDescriptor = AudioDescriptor(frame: avframe.pointee)""",
        """        let matches = descriptor == avframe.pointee
        if swrContext == nil || !matches || outChannel != descriptor.outChannel {
            let newDescriptor = matches ? descriptor : AudioDescriptor(frame: avframe.pointee)""")])

apply(path.with_name("AudioEnginePlayer.swift"),
      "b9d8d94e10631f90288f0e0e48bcb681d5ab43e06e1a566bb0213505a90b1e05",
      "a50fecd539140a7b57fe007192c22ddb70ac2d11c86efe4414018e7229a7062e",
      [("    private let timePitch = AVAudioUnitTimePitch()",
        "    private lazy var timePitch = AVAudioUnitTimePitch()"),
       ("    public weak var renderSource: OutputRenderSourceDelegate?",
        """    public private(set) var needsFirstFrame = true
    public weak var renderSource: OutputRenderSourceDelegate? {
        didSet { needsFirstFrame = true }
    }"""),
       ("""    public required init() {
        engine.attach(timePitch)
        if let audioUnit = engine.outputNode.audioUnit {
            addRenderNotify(audioUnit: audioUnit)
        }
        #if !os(macOS)
        outputLatency = AVAudioSession.sharedInstance().outputLatency
        #endif
    }

    public func prepare(audioFormat: AVAudioFormat) {
        if sourceNodeAudioFormat == audioFormat {
            return
        }""",
        """    public required init() {}

    private static func valid(_ format: AVAudioFormat) -> Bool {
        format.channelCount > 0 && format.sampleRate.isFinite && format.sampleRate > 0
    }

    public func prepare(audioFormat: AVAudioFormat) {
        guard Self.valid(audioFormat), sourceNodeAudioFormat != audioFormat else { return }
        let isRunning = engine.isRunning
        if let sourceNode {
            engine.stop()
            engine.reset()
            engine.detach(sourceNode)
        } else {
            engine.attach(timePitch)
            if let audioUnit = engine.outputNode.audioUnit {
                addRenderNotify(audioUnit: audioUnit)
            }
        }
        #if !os(macOS)
        outputLatency = AVAudioSession.sharedInstance().outputLatency
        #endif"""),
       ("""        let isRunning = engine.isRunning
        engine.stop()
        engine.reset()
""", ""),
       ('        KSLog("[audio] new sourceNode inputFormat: \\(sourceNode.inputFormat(forBus: 0))")\n', ""),
       ("""    public func play() {
        if !engine.isRunning {""",
        """    public func play() {
        if !engine.isRunning {
            if needsFirstFrame {
                guard let frame = renderSource?.getAudioOutputRender(), Self.valid(frame.audioFormat) else { return }
                prepare(audioFormat: frame.audioFormat)
                currentRender = frame
                needsFirstFrame = false
            }"""),
       ("""            if timestamp.pointee.mSampleTime == 0 {
                return noErr
            }
            self?.audioPlayerShouldInputData(ioData: UnsafeMutableAudioBufferListPointer(audioBufferList), numberOfFrames: frameCount)""",
        """            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard timestamp.pointee.mSampleTime != 0, let self else {
                AudioEnginePlayer.clearAudioBuffers(buffers)
                return noErr
            }
            self.audioPlayerShouldInputData(ioData: buffers, numberOfFrames: frameCount)"""),
       ("""    private func audioPlayerShouldInputData(ioData: UnsafeMutableAudioBufferListPointer, numberOfFrames: UInt32) {""",
        """    private static func clearAudioBuffers(_ buffers: UnsafeMutableAudioBufferListPointer) {
        for buffer in buffers {
            if let destination = buffer.mData {
                memset(destination, 0, Int(buffer.mDataByteSize))
            }
        }
    }

    private func audioPlayerShouldInputData(ioData: UnsafeMutableAudioBufferListPointer, numberOfFrames: UInt32) {"""),
       ("""        if let currentRender {
            let currentPreparePosition""",
        """        if let currentRender, currentRenderReadOffset > 0 {
            let currentPreparePosition"""),
       ("""            if sourceNodeAudioFormat != currentRender.audioFormat {
                runOnMainThread""",
        """            if sourceNodeAudioFormat != currentRender.audioFormat {
                AudioEnginePlayer.clearAudioBuffers(ioData)
                runOnMainThread""")])

# Retain the display layer and its PiP content source across resolution changes.
apply(path.with_name("MetalPlayView.swift"),
      "571c51b2f067406896c493e1cd349e8f933934c3fd797780ee54b11d49807ea7",
      "15e39dd69ff40337577551989c760c2f5d2d6071b9ee21870481632047267e08",
      [("""                displayView.removeFromSuperview()
                displayView = AVSampleBufferDisplayView()
                displayView.frame = frame
                addSubview(displayView)""",
        """                displayView.displayLayer.flush()""")])
