import AVFoundation

/// Сжатие звука для потока в Deepgram: 16 кГц mono Int16 → Ogg Opus (~24 кбит/с вместо
/// 256 кбит/с сырого PCM). На плохой сети (потери пакетов) поток в 10 раз легче и меньше
/// отстаёт. Кодирует системный AVAudioConverter, обёртку Ogg пишем сами (RFC 3533 / 7845).
/// Один экземпляр = один Ogg-поток = одно соединение (на переподключении создаётся новый).
/// Не потокобезопасен: вызывать с одной очереди.
final class OggOpusEncoder {
    static let bitRate = 24000
    private let sampleRate = 16000.0
    private let frameSize = 320            // 20 мс при 16 кГц
    private let converter: AVAudioConverter
    private let inFormat: AVAudioFormat
    private let outFormat: AVAudioFormat
    private let serial = UInt32.random(in: 1...UInt32.max)
    private var pageSeq: UInt32 = 0
    private var granule: Int64 = 0         // в единицах 48 кГц (так требует Opus в Ogg)
    private var headerSent = false
    private var pendingInput: [Float] = []

    init?() {
        guard let inF = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                      channels: 1, interleaved: false) else { return nil }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatOpus, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: UInt32(320), mBytesPerFrame: 0,
            mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard let outF = AVAudioFormat(streamDescription: &asbd),
              let conv = AVAudioConverter(from: inF, to: outF) else { return nil }
        conv.bitRate = Self.bitRate
        inFormat = inF; outFormat = outF; converter = conv
    }

    /// Кодирует очередную порцию; возвращает готовые Ogg-страницы (может быть пусто,
    /// если накопилось меньше 20 мс). Первый вызов добавляет заголовки потока.
    func encode(_ samples: [Int16]) -> Data {
        var out = Data()
        if !headerSent {
            headerSent = true
            out.append(page(packets: [opusHead()], headerType: 0x02, granule: 0))
            out.append(page(packets: [opusTags()], headerType: 0x00, granule: 0))
        }
        pendingInput.append(contentsOf: samples.map { Float($0) / 32768 })
        let frames = (pendingInput.count / frameSize) * frameSize
        guard frames > 0 else { return out }
        let chunk = Array(pendingInput.prefix(frames))
        pendingInput.removeFirst(frames)
        let packets = encodePackets(chunk)
        guard !packets.isEmpty else { return out }
        // Не больше 255 сегментов на страницу; пакеты по ~60 байт — с запасом.
        var batch: [Data] = []
        var segs = 0
        for p in packets {
            let n = p.count / 255 + 1
            if segs + n > 255 { out.append(flush(&batch)); segs = 0 }
            batch.append(p); segs += n
        }
        if !batch.isEmpty { out.append(flush(&batch)) }
        return out
    }

    private func flush(_ batch: inout [Data]) -> Data {
        granule += Int64(batch.count * frameSize * 3)   // 16 кГц → 48 кГц
        let d = page(packets: batch, headerType: 0x00, granule: granule)
        batch.removeAll()
        return d
    }

    private func encodePackets(_ pcm: [Float]) -> [Data] {
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(pcm.count))
        else { return [] }
        inBuf.frameLength = AVAudioFrameCount(pcm.count)
        pcm.withUnsafeBufferPointer { src in
            inBuf.floatChannelData![0].update(from: src.baseAddress!, count: pcm.count)
        }
        let maxPackets = pcm.count / frameSize + 2
        let outBuf = AVAudioCompressedBuffer(format: outFormat, packetCapacity: AVAudioPacketCount(maxPackets),
                                             maximumPacketSize: max(converter.maximumOutputPacketSize, 1500))
        var fed = false
        var err: NSError?
        let status = converter.convert(to: outBuf, error: &err) { _, st in
            if fed { st.pointee = .noDataNow; return nil }
            fed = true
            st.pointee = .haveData
            return inBuf
        }
        guard status != .error, let descs = outBuf.packetDescriptions else { return [] }
        var res: [Data] = []
        for i in 0..<Int(outBuf.packetCount) {
            let d = descs[i]
            res.append(Data(bytes: outBuf.data.advanced(by: Int(d.mStartOffset)), count: Int(d.mDataByteSize)))
        }
        return res
    }

    // MARK: - Ogg

    private func opusHead() -> Data {
        var d = Data("OpusHead".utf8)
        d.append(1)                      // версия
        d.append(1)                      // каналы
        d.append(le16(0))                // pre-skip: задержку кодера не вычитаем (≈6 мс, на метки времени не влияет)
        d.append(le32(UInt32(sampleRate)))
        d.append(le16(0))                // gain
        d.append(0)                      // mapping family
        return d
    }

    private func opusTags() -> Data {
        let vendor = Data("SolarCopilot".utf8)
        var d = Data("OpusTags".utf8)
        d.append(le32(UInt32(vendor.count))); d.append(vendor)
        d.append(le32(0))
        return d
    }

    private func page(packets: [Data], headerType: UInt8, granule: Int64) -> Data {
        var lacing: [UInt8] = []
        for p in packets {
            var n = p.count
            while n >= 255 { lacing.append(255); n -= 255 }
            lacing.append(UInt8(n))
        }
        var d = Data("OggS".utf8)
        d.append(0)
        d.append(headerType)
        d.append(le64(UInt64(bitPattern: granule)))
        d.append(le32(serial))
        d.append(le32(pageSeq)); pageSeq += 1
        d.append(le32(0))                // CRC — ниже
        d.append(UInt8(lacing.count))
        d.append(contentsOf: lacing)
        for p in packets { d.append(p) }
        let crc = Self.crc(d)
        d.replaceSubrange(22..<26, with: le32(crc))
        return d
    }

    private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var r = UInt32(i) << 24
        for _ in 0..<8 { r = (r & 0x8000_0000) != 0 ? (r << 1) ^ 0x04C1_1DB7 : r << 1 }
        return r
    }

    private static func crc(_ d: Data) -> UInt32 {
        var c: UInt32 = 0
        for b in d { c = (c << 8) ^ crcTable[Int(((c >> 24) & 0xFF) ^ UInt32(b))] }
        return c
    }

    private func le16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    private func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    private func le64(_ v: UInt64) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
}
