import Foundation

enum QishuiAudioError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

/// 汽水音乐加密音频解密器。
///
/// 汽水 VIP / 付费曲目返回的是「加密 m4a」：
/// - `moov/trak/mdia/minf/stbl/senc` 里按 sample 存放 8 字节 IV
/// - 每个 sample 用 AES-128-CTR 单独解密（IV = 8 字节 IV + 8 字节 0）
/// - `stsd` 里的编码标识是 `enca`，解密后要改回 `mp4a`，否则 AVPlayer 不认
///
/// 密钥来自播放接口返回的 `play_auth`（spade 混淆串）：先 base64 解码，
/// 再按位还原出 32 位 hex key。算法与 musicdl 的 SpadeDecryptor / AudioDecryptor 一致。
final class QishuiAudioDecryptor {
    static let shared = QishuiAudioDecryptor()

    private let session: URLSession
    private let cacheDirectory: URL

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.httpShouldSetCookies = false
        session = URLSession(configuration: config)

        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        cacheDirectory = base.appendingPathComponent("qishui-decrypted", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    func cachedFile(trackID: Int) -> URL? {
        let url = cacheDirectory.appendingPathComponent("\(trackID).m4a")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 1024 else { return nil }
        return url
    }

    /// 下载加密音频 → 解密 → 落盘缓存，返回本地 m4a 地址。
    func localFile(trackID: Int, remoteURL: URL, playAuth: String) async throws -> URL {
        if let cached = cachedFile(trackID: trackID) { return cached }

        var request = URLRequest(url: remoteURL)
        request.timeoutInterval = 60
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw QishuiAudioError.message("汽水加密音频下载失败")
        }
        guard data.count > 1024 else { throw QishuiAudioError.message("汽水音频内容为空") }

        let decrypted = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.decrypt(data, playAuth: playAuth))
            }
        }
        guard let decrypted else { throw QishuiAudioError.message("汽水音频解密失败（密钥或文件结构不匹配）") }

        let destination = cacheDirectory.appendingPathComponent("\(trackID).m4a")
        try? FileManager.default.removeItem(at: destination)
        do {
            try decrypted.write(to: destination, options: .atomic)
        } catch {
            throw QishuiAudioError.message("汽水解密文件写入失败：\(error.localizedDescription)")
        }
        return destination
    }

    // MARK: - 解密主流程

    static func decrypt(_ data: Data, playAuth: String) -> Data? {
        guard let hexKey = spadeKey(fromPlayAuth: playAuth),
              let keyData = Data(hexString: hexKey),
              keyData.count == kCCKeySizeAES128 else { return nil }
        return decryptMP4(data, key: [UInt8](keyData))
    }

    private static func decryptMP4(_ data: Data, key: [UInt8]) -> Data? {
        var bytes = [UInt8](data)
        guard let moov = findBox(bytes, "moov", 0, bytes.count),
              let trak = findBox(bytes, "trak", moov.offset + 8, moov.offset + moov.size),
              let mdia = findBox(bytes, "mdia", trak.offset + 8, trak.offset + trak.size),
              let minf = findBox(bytes, "minf", mdia.offset + 8, mdia.offset + mdia.size),
              let stbl = findBox(bytes, "stbl", minf.offset + 8, minf.offset + minf.size),
              let stsz = findBox(bytes, "stsz", stbl.offset + 8, stbl.offset + stbl.size) else { return nil }
        guard let senc = findBox(bytes, "senc", moov.offset + 8, moov.offset + moov.size)
                ?? findBox(bytes, "senc", stbl.offset + 8, stbl.offset + stbl.size) else { return nil }
        guard let mdat = findBox(bytes, "mdat", 0, bytes.count) else { return nil }

        // stsz：version/flags(4) sample_size(4) sample_count(4) [sizes]
        let stszBase = stsz.offset + 8
        guard stszBase + 12 <= bytes.count else { return nil }
        let fixedSampleSize = readU32(bytes, stszBase + 4)
        let sampleCount = readU32(bytes, stszBase + 8)
        guard sampleCount > 0, sampleCount < 10_000_000 else { return nil }
        var sampleSizes: [Int] = []
        if fixedSampleSize != 0 {
            sampleSizes = Array(repeating: fixedSampleSize, count: sampleCount)
        } else {
            let sizesBase = stszBase + 12
            guard sizesBase + sampleCount * 4 <= bytes.count else { return nil }
            sampleSizes.reserveCapacity(sampleCount)
            for index in 0..<sampleCount {
                sampleSizes.append(readU32(bytes, sizesBase + index * 4))
            }
        }

        // senc：flags(4) sample_count(4) [iv(8) + optional subsample(2 + n*6)]
        let sencBase = senc.offset + 8
        guard sencBase + 8 <= bytes.count else { return nil }
        let sencFlags = readU32(bytes, sencBase) & 0x00FF_FFFF
        let sencCount = readU32(bytes, sencBase + 4)
        guard sencCount > 0 else { return nil }
        var ivs: [[UInt8]] = []
        var cursor = sencBase + 8
        for _ in 0..<sencCount {
            guard cursor + 8 <= bytes.count else { return nil }
            ivs.append(Array(bytes[cursor..<(cursor + 8)]) + [UInt8](repeating: 0, count: 8))
            cursor += 8
            if sencFlags & 0x02 != 0 {
                guard cursor + 2 <= bytes.count else { return nil }
                let subCount = Int(readU16(bytes, cursor))
                cursor += 2 + subCount * 6
            }
        }

        // 逐 sample 解密
        var decrypted = [UInt8]()
        decrypted.reserveCapacity(mdat.size - 8)
        var readPtr = mdat.offset + 8
        for index in 0..<sampleSizes.count {
            let size = sampleSizes[index]
            guard readPtr + size <= bytes.count else { return nil }
            let sample = Array(bytes[readPtr..<(readPtr + size)])
            if index < ivs.count, let plain = aesCTR(sample, key: key, iv: ivs[index]) {
                decrypted.append(contentsOf: plain)
            } else {
                decrypted.append(contentsOf: sample)
            }
            readPtr += size
        }
        guard decrypted.count == mdat.size - 8 else { return nil }
        bytes.replaceSubrange((mdat.offset + 8)..<(mdat.offset + mdat.size), with: decrypted)

        // enca → mp4a，否则 AVPlayer 拒绝播放
        if let stsd = findBox(bytes, "stsd", stbl.offset + 8, stbl.offset + stbl.size) {
            replaceFirst(&bytes, pattern: Array("enca".utf8), replacement: Array("mp4a".utf8), start: stsd.offset, end: min(stsd.offset + stsd.size, bytes.count))
        }

        return Data(bytes)
    }

    // MARK: - spade 密钥还原

    static func spadeKey(fromPlayAuth playAuth: String) -> String? {
        guard let raw = Data(base64Encoded: playAuth), raw.count > 3 else { return nil }
        let bytes = [UInt8](raw)
        let paddingLength = Int(bytes[0] ^ bytes[1] ^ bytes[2]) - 48
        guard paddingLength >= 0,
              bytes.count - paddingLength - 2 > 0,
              bytes.count >= paddingLength + 3 else { return nil }

        let inner = decryptSpadeInner(Array(bytes[1..<(bytes.count - paddingLength)]))
        guard !inner.isEmpty else { return nil }

        let endIndex = 1 + (bytes.count - paddingLength - 2) - decodeBase36(inner[0])
        guard endIndex > 1, endIndex <= inner.count else { return nil }

        let keyBytes = inner[1..<endIndex]
        guard keyBytes.count == 32 else { return nil }
        return String(decoding: keyBytes, as: UTF8.self)
    }

    private static func decryptSpadeInner(_ key: [UInt8]) -> [UInt8] {
        var buff = [UInt8(0xFA), UInt8(0x55)]
        buff.append(contentsOf: key)
        var output = [UInt8](repeating: 0, count: key.count)
        for index in 0..<key.count {
            let mixed = Int(key[index] ^ buff[index]) - bitCount(index) - 21
            output[index] = UInt8(mixed >= 0 ? mixed : ((mixed % 255) + 255) % 255)
        }
        return output
    }

    private static func bitCount(_ value: Int) -> Int {
        let n = UInt32(truncatingIfNeeded: value)
        let a = n - ((n >> 1) & 0x5555_5555)
        let b = (a & 0x3333_3333) + ((a >> 2) & 0x3333_3333)
        let c = (b &+ (b >> 4)) & 0x0F0F_0F0F
        return Int((c &* 0x0101_0101) >> 24)
    }

    private static func decodeBase36(_ value: UInt8) -> Int {
        let v = Int(value)
        if v >= 48, v <= 57 { return v - 48 }
        if v >= 97, v <= 122 { return v - 97 + 10 }
        return 0xFF
    }

    // MARK: - AES-CTR

    private static func aesCTR(_ input: [UInt8], key: [UInt8], iv: [UInt8]) -> [UInt8]? {
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128 else { return nil }
        var cryptor: CCCryptorRef?
        let createStatus = key.withUnsafeBytes { keyPtr in
            iv.withUnsafeBytes { ivPtr in
                CCCryptorCreateWithMode(
                    CCOperation(kCCDecrypt),
                    CCMode(kCCModeCTR),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding),
                    ivPtr.baseAddress,
                    keyPtr.baseAddress,
                    key.count,
                    nil, 0, 0,
                    CCModeOptions(kCCModeOptionCTR_BE),
                    &cryptor
                )
            }
        }
        guard createStatus == kCCSuccess, let cryptor else { return nil }
        defer { CCCryptorRelease(cryptor) }

        var output = [UInt8](repeating: 0, count: input.count + kCCBlockSizeAES128)
        var moved = 0
        let updateStatus = input.withUnsafeBytes { inPtr in
            output.withUnsafeMutableBytes { outPtr in
                CCCryptorUpdate(cryptor, inPtr.baseAddress, input.count, outPtr.baseAddress, output.count, &moved)
            }
        }
        guard updateStatus == kCCSuccess, moved == input.count else { return nil }
        return Array(output[0..<moved])
    }

    // MARK: - MP4 box 工具

    private static func findBox(_ bytes: [UInt8], _ type: String, _ start: Int, _ end: Int) -> (offset: Int, size: Int)? {
        let target = Array(type.utf8)
        var pos = start
        let limit = min(end, bytes.count)
        while pos + 8 <= limit {
            let size = readU32(bytes, pos)
            if size < 8 { return nil }
            if pos + size > limit { return nil }
            if Array(bytes[(pos + 4)..<(pos + 8)]) == target {
                return (pos, size)
            }
            pos += size
        }
        return nil
    }

    private static func readU32(_ bytes: [UInt8], _ offset: Int) -> Int {
        guard offset + 4 <= bytes.count else { return 0 }
        return (Int(bytes[offset]) << 24) | (Int(bytes[offset + 1]) << 16) | (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
    }

    private static func readU16(_ bytes: [UInt8], _ offset: Int) -> Int {
        guard offset + 2 <= bytes.count else { return 0 }
        return (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
    }

    private static func replaceFirst(_ bytes: inout [UInt8], pattern: [UInt8], replacement: [UInt8], start: Int, end: Int) {
        guard !pattern.isEmpty, start >= 0, end <= bytes.count, end - start >= pattern.count else { return }
        var index = start
        while index + pattern.count <= end {
            if Array(bytes[index..<(index + pattern.count)]) == pattern {
                bytes.replaceSubrange(index..<(index + pattern.count), with: replacement)
                return
            }
            index += 1
        }
    }
}

private extension Data {
    init?(hexString: String) {
        let cleaned = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count % 2 == 0, !cleaned.isEmpty else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(cleaned.count / 2)
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self = Data(bytes)
    }
}
