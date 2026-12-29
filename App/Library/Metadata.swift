import AVFoundation
import Foundation

/// Tags we care about, cached per file so rescans don't reopen every track.
struct TrackInfo: Codable, Equatable {
    var title: String?
    var artist: String?
    var albumArtist: String?
    var album: String?
    var trackNumber: Int?
    var discNumber: Int?
    var year: Int?
    var duration: Double = 0
    var isSpatial = false
    var hasEmbeddedArt = false
    /// MusicBrainz release ID, written by Picard and most taggers.
    var musicBrainzAlbumID: String?
}

enum MetadataReader {
    static func read(url: URL) async -> TrackInfo {
        var info: TrackInfo
        if url.pathExtension.lowercased() == "flac", let flac = FLACReader.read(url: url, wantPicture: false) {
            info = TrackInfo()
            info.title = flac.tags["TITLE"]
            info.artist = flac.tags["ARTIST"]
            info.albumArtist = flac.tags["ALBUMARTIST"] ?? flac.tags["ALBUM ARTIST"]
            info.album = flac.tags["ALBUM"]
            info.trackNumber = leadingNumber(flac.tags["TRACKNUMBER"])
            info.discNumber = leadingNumber(flac.tags["DISCNUMBER"])
            info.year = leadingNumber(flac.tags["DATE"] ?? flac.tags["YEAR"])
            info.duration = flac.duration
            info.isSpatial = flac.channels > 2
            info.hasEmbeddedArt = flac.hasPicture
            info.musicBrainzAlbumID = flac.tags["MUSICBRAINZ_ALBUMID"]
        } else {
            info = await readWithAVFoundation(url: url)
            if url.pathExtension.lowercased() == "opus", let opus = OpusTagReader.read(url: url) {
                info.title = opus.title ?? info.title
                info.artist = opus.artist ?? info.artist
                info.albumArtist = opus.albumArtist ?? info.albumArtist
                info.album = opus.album ?? info.album
                info.trackNumber = opus.trackNumber ?? info.trackNumber
                info.discNumber = opus.discNumber ?? info.discNumber
                info.year = opus.year ?? info.year
                if opus.duration > 0 { info.duration = opus.duration }
                info.musicBrainzAlbumID = opus.musicBrainzAlbumID ?? info.musicBrainzAlbumID
            }
        }

        // Filename fallbacks: "01 - Title.mp3", "1-03 Title.flac", "03. Title.m4a"
        let parsed = parseFilename(url.deletingPathExtension().lastPathComponent)
        if info.title?.isEmpty ?? true {
            info.title = Formatting.songTitle(parsed.title, without: [info.album, info.artist, info.albumArtist].compactMap { $0 })
        }
        if info.trackNumber == nil { info.trackNumber = parsed.number }
        return info
    }

    private static func readWithAVFoundation(url: URL) async -> TrackInfo {
        var info = TrackInfo()
        let asset = AVURLAsset(url: url)
        if let duration = try? await asset.load(.duration), duration.isNumeric {
            info.duration = duration.seconds
        }

        let formatItems = (try? await asset.load(.metadata)) ?? []
        let commonItems = (try? await asset.load(.commonMetadata)) ?? []
        let items = formatItems + commonItems

        func string(_ identifiers: [AVMetadataIdentifier]) async -> String? {
            for item in items {
                guard let identifier = item.identifier, identifiers.contains(identifier) else { continue }
                if let value = try? await item.load(.stringValue), !value.trimmingCharacters(in: .whitespaces).isEmpty {
                    return value.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            return nil
        }

        /// ID3 stores "3/12" as text; iTunes "trkn"/"disk" are 8 bytes with the number at offset 2.
        func number(_ identifiers: [AVMetadataIdentifier]) async -> Int? {
            for item in items {
                guard let identifier = item.identifier, identifiers.contains(identifier) else { continue }
                if let text = try? await item.load(.stringValue), let value = leadingNumber(text) { return value }
                if let value = try? await item.load(.numberValue), value.intValue > 0 { return value.intValue }
                if let data = try? await item.load(.dataValue), data.count >= 4 {
                    let bytes = [UInt8](data)
                    let value = Int(bytes[2]) << 8 | Int(bytes[3])
                    if value > 0 { return value }
                }
            }
            return nil
        }

        info.title = await string([.commonIdentifierTitle, .id3MetadataTitleDescription, .iTunesMetadataSongName])
        info.artist = await string([.commonIdentifierArtist, .id3MetadataLeadPerformer, .iTunesMetadataArtist])
        info.album = await string([.commonIdentifierAlbumName, .id3MetadataAlbumTitle, .iTunesMetadataAlbum])
        info.albumArtist = await string([.iTunesMetadataAlbumArtist, .id3MetadataBand])
        info.trackNumber = await number([.id3MetadataTrackNumber, .iTunesMetadataTrackNumber])
        info.discNumber = await number([.id3MetadataPartOfASet, .iTunesMetadataDiscNumber])
        let yearText = await string([.id3MetadataYear, .id3MetadataRecordingTime,
                                     .iTunesMetadataReleaseDate, .commonIdentifierCreationDate])
        info.year = leadingNumber(yearText)

        let artworkIDs: [AVMetadataIdentifier] = [.commonIdentifierArtwork, .id3MetadataAttachedPicture, .iTunesMetadataCoverArt]
        info.hasEmbeddedArt = items.contains { item in
            guard let identifier = item.identifier else { return false }
            return artworkIDs.contains(identifier)
        }

        if let tracks = try? await asset.loadTracks(withMediaType: .audio) {
            for track in tracks {
                let descriptions = (try? await track.load(.formatDescriptions)) ?? []
                for description in descriptions {
                    guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else { continue }
                    if asbd.mFormatID == kAudioFormatEnhancedAC3 || asbd.mChannelsPerFrame > 2 {
                        info.isSpatial = true
                    }
                }
            }
        }
        return info
    }

    static func embeddedArtwork(url: URL) async -> Data? {
        if url.pathExtension.lowercased() == "flac" {
            return FLACReader.read(url: url, wantPicture: true)?.picture
        }
        let asset = AVURLAsset(url: url)
        let formatItems = (try? await asset.load(.metadata)) ?? []
        let commonItems = (try? await asset.load(.commonMetadata)) ?? []
        let items = formatItems + commonItems
        let artworkIDs: [AVMetadataIdentifier] = [.commonIdentifierArtwork, .id3MetadataAttachedPicture, .iTunesMetadataCoverArt]
        for item in items {
            guard let identifier = item.identifier, artworkIDs.contains(identifier) else { continue }
            if let data = try? await item.load(.dataValue), !data.isEmpty { return data }
        }
        return nil
    }

    static func leadingNumber(_ text: String?) -> Int? {
        guard let text else { return nil }
        let digits = text.trimmingCharacters(in: .whitespaces).prefix { $0.isNumber }
        guard let value = Int(digits), value > 0 else { return nil }
        return value
    }

    static func parseFilename(_ name: String) -> (number: Int?, title: String) {
        var rest = Substring(name)
        var number: Int?
        let digits = rest.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count <= 3 {
            var after = rest.dropFirst(digits.count)
            // "1-03 Title": disc-track
            let trackDigits = after.first == "-" ? after.dropFirst().prefix(while: { $0.isNumber }) : Substring()
            if !trackDigits.isEmpty {
                number = Int(trackDigits)
                after = after.dropFirst(1 + trackDigits.count)
            } else {
                number = Int(digits)
            }
            let separators: Set<Character> = [" ", ".", "-", "_", ")"]
            let trimmed = after.drop { separators.contains($0) }
            let startsWithSeparator = after.first.map { separators.contains($0) } ?? false
            if !trimmed.isEmpty, startsWithSeparator {
                rest = trimmed
            } else {
                number = nil
            }
        }
        let title = rest.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
        return (number, title.isEmpty ? name : title)
    }
}

/// Reads OpusTags from the Ogg stream; AVFoundation doesn't consistently expose Vorbis comments.
enum OpusTagReader {
    private static let maximumPacketSize = 16 * 1024 * 1024

    static func read(url: URL) -> TrackInfo? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        var packet: [UInt8] = []
        var packetIndex = 0
        var serial: UInt32?
        var preSkip: UInt64?
        var lastGranule: UInt64?
        var info: TrackInfo?
        while let header = readExactly(handle, count: 27) {
            guard Array(header[0..<4]) == Array("OggS".utf8), header[4] == 0 else { return nil }
            let pageSerial = readUInt32(header, 14)
            if let serial, serial != pageSerial { break }
            serial = pageSerial
            let granule = readUInt64(header, 6)
            if granule != .max { lastGranule = granule }

            let segmentCount = Int(header[26])
            guard let lacing = readExactly(handle, count: segmentCount) else { return nil }
            let payloadSize = lacing.reduce(0) { $0 + Int($1) }
            if info == nil {
                guard let payload = readExactly(handle, count: payloadSize) else { return nil }
                var offset = 0
                for segment in lacing {
                    let length = Int(segment)
                    guard packet.count + length <= maximumPacketSize, offset + length <= payload.count else { return nil }
                    packet.append(contentsOf: payload[offset..<(offset + length)])
                    offset += length
                    guard length < 255 else { continue }

                    if packetIndex == 0 {
                        guard packet.starts(with: Array("OpusHead".utf8)), packet.count >= 12 else { return nil }
                        preSkip = UInt64(packet[10]) | UInt64(packet[11]) << 8
                    } else if packetIndex == 1 {
                        guard let comments = OpusCommentPacket.parse(packet) else { return nil }
                        info = comments.trackInfo
                    }
                    packetIndex += 1
                    packet.removeAll(keepingCapacity: true)
                    if info != nil { break }
                }
            } else if payloadSize > 0 {
                guard let offset = try? handle.offset(),
                      (try? handle.seek(toOffset: offset + UInt64(payloadSize))) != nil else { return nil }
            }
            if header[5] & 0x04 != 0 { break }
        }
        guard var info else { return nil }
        if let lastGranule, let preSkip, lastGranule > preSkip {
            info.duration = Double(lastGranule - preSkip) / 48_000
        }
        return info
    }

    private static func readExactly(_ handle: FileHandle, count: Int) -> [UInt8]? {
        guard let data = try? handle.read(upToCount: count), data.count == count else { return nil }
        return Array(data)
    }

    private static func readUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }

    private static func readUInt64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[offset + $1]) << ($1 * 8) }
    }
}

/// The vendor and comments in an OpusTags packet. Keeping raw comment bytes preserves tags this
/// app doesn't edit, including embedded artwork.
struct OpusCommentPacket {
    var vendor: [UInt8]
    var comments: [[UInt8]]
    var trailing: [UInt8]

    static func parse(_ packet: [UInt8]) -> OpusCommentPacket? {
        guard packet.starts(with: Array("OpusTags".utf8)) else { return nil }
        var offset = 8

        func readLength() -> Int? {
            guard offset + 4 <= packet.count else { return nil }
            let length = UInt32(packet[offset]) | UInt32(packet[offset + 1]) << 8
                | UInt32(packet[offset + 2]) << 16 | UInt32(packet[offset + 3]) << 24
            offset += 4
            return Int(length)
        }

        guard let vendorLength = readLength(), vendorLength <= packet.count - offset else { return nil }
        let vendor = Array(packet[offset..<(offset + vendorLength)])
        offset += vendorLength
        guard let count = readLength(), count <= (packet.count - offset) / 4 else { return nil }

        var comments: [[UInt8]] = []
        for _ in 0..<count {
            guard let length = readLength(), length <= packet.count - offset else { return nil }
            comments.append(Array(packet[offset..<(offset + length)]))
            offset += length
        }
        return OpusCommentPacket(vendor: vendor, comments: comments, trailing: Array(packet[offset...]))
    }

    var trackInfo: TrackInfo {
        var tags: [String: String] = [:]
        for comment in comments {
            let text = String(decoding: comment, as: UTF8.self)
            guard let equals = text.firstIndex(of: "=") else { continue }
            let key = text[..<equals].uppercased()
            let value = text[text.index(after: equals)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if tags[key] == nil, !value.isEmpty { tags[key] = value }
        }
        func first(_ keys: [String]) -> String? { keys.lazy.compactMap { tags[$0] }.first }
        var info = TrackInfo()
        info.title = first(["TITLE"])
        info.artist = first(["ARTIST"])
        info.albumArtist = first(["ALBUMARTIST", "ALBUM ARTIST", "ALBUM_ARTIST"])
        info.album = first(["ALBUM"])
        info.trackNumber = MetadataReader.leadingNumber(first(["TRACKNUMBER", "TRACK"]))
        info.discNumber = MetadataReader.leadingNumber(first(["DISCNUMBER", "DISC"]))
        info.year = MetadataReader.leadingNumber(first(["DATE", "YEAR"]))
        info.musicBrainzAlbumID = first(["MUSICBRAINZ_ALBUMID"])
        return info
    }

    func serialized() -> [UInt8]? {
        guard vendor.count <= Int(UInt32.max), comments.count <= Int(UInt32.max),
              comments.allSatisfy({ $0.count <= Int(UInt32.max) }) else { return nil }
        var packet = Array("OpusTags".utf8)

        func appendLength(_ value: Int, to packet: inout [UInt8]) {
            let length = UInt32(value)
            packet += [UInt8(length & 0xFF), UInt8(length >> 8 & 0xFF),
                       UInt8(length >> 16 & 0xFF), UInt8(length >> 24 & 0xFF)]
        }

        appendLength(vendor.count, to: &packet)
        packet += vendor
        appendLength(comments.count, to: &packet)
        for comment in comments {
            appendLength(comment.count, to: &packet)
            packet += comment
        }
        packet += trailing
        return packet
    }
}

/// Minimal FLAC metadata reader: STREAMINFO, Vorbis comments and the front-cover PICTURE block.
/// AVFoundation plays FLAC fine but doesn't reliably expose its tags.
enum FLACReader {
    struct Result {
        var tags: [String: String] = [:]
        var duration: Double = 0
        var channels = 2
        var hasPicture = false
        var picture: Data?
    }

    static func read(url: URL, wantPicture: Bool) -> Result? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let magic = try? handle.read(upToCount: 4), magic == Data("fLaC".utf8) else { return nil }

        var result = Result()
        var bestPictureType: UInt32 = .max
        while true {
            guard let header = try? handle.read(upToCount: 4), header.count == 4 else { break }
            let bytes = [UInt8](header)
            let isLast = bytes[0] & 0x80 != 0
            let type = bytes[0] & 0x7F
            let length = Int(bytes[1]) << 16 | Int(bytes[2]) << 8 | Int(bytes[3])

            switch type {
            case 0, 4:
                guard let block = try? handle.read(upToCount: length), block.count == length else { return result }
                if type == 0 { parseStreamInfo([UInt8](block), into: &result) } else { parseComments([UInt8](block), into: &result) }
            case 6:
                result.hasPicture = true
                if wantPicture {
                    guard let block = try? handle.read(upToCount: length), block.count == length else { return result }
                    if let picture = parsePicture([UInt8](block)) {
                        // Type 3 is "front cover"; otherwise keep the first picture.
                        let rank: UInt32 = picture.type == 3 ? 0 : picture.type + 1
                        if rank < bestPictureType {
                            bestPictureType = rank
                            result.picture = picture.data
                        }
                    }
                } else {
                    guard skip(handle, length) else { return result }
                }
            default:
                guard skip(handle, length) else { return result }
            }
            if isLast { break }
        }
        return result
    }

    private static func skip(_ handle: FileHandle, _ length: Int) -> Bool {
        guard let offset = try? handle.offset() else { return false }
        return (try? handle.seek(toOffset: offset + UInt64(length))) != nil
    }

    private static func parseStreamInfo(_ block: [UInt8], into result: inout Result) {
        guard block.count >= 18 else { return }
        // Bytes 10...17: 20 bits sample rate, 3 bits channels-1, 5 bits bps-1, 36 bits total samples.
        let sampleRate = Int(block[10]) << 12 | Int(block[11]) << 4 | Int(block[12]) >> 4
        result.channels = Int((block[12] >> 1) & 0x07) + 1
        var totalSamples = UInt64(block[13] & 0x0F)
        for index in 14...17 { totalSamples = totalSamples << 8 | UInt64(block[index]) }
        if sampleRate > 0 { result.duration = Double(totalSamples) / Double(sampleRate) }
    }

    private static func parseComments(_ block: [UInt8], into result: inout Result) {
        var offset = 0
        func u32() -> Int? {
            guard offset + 4 <= block.count else { return nil }
            let value = Int(block[offset]) | Int(block[offset + 1]) << 8 | Int(block[offset + 2]) << 16 | Int(block[offset + 3]) << 24
            offset += 4
            return value
        }
        guard let vendorLength = u32(), offset + vendorLength <= block.count else { return }
        offset += vendorLength
        guard let count = u32() else { return }
        for _ in 0..<count {
            guard let length = u32(), length >= 0, offset + length <= block.count else { return }
            let comment = String(decoding: block[offset..<(offset + length)], as: UTF8.self)
            offset += length
            guard let equals = comment.firstIndex(of: "=") else { continue }
            let key = comment[..<equals].uppercased()
            let value = comment[comment.index(after: equals)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if result.tags[key] == nil, !value.isEmpty { result.tags[key] = value }
        }
    }

    private static func parsePicture(_ block: [UInt8]) -> (type: UInt32, data: Data)? {
        var offset = 0
        func u32() -> Int? {
            guard offset + 4 <= block.count else { return nil }
            let value = Int(block[offset]) << 24 | Int(block[offset + 1]) << 16 | Int(block[offset + 2]) << 8 | Int(block[offset + 3])
            offset += 4
            return value
        }
        guard let type = u32(), let mimeLength = u32() else { return nil }
        offset += mimeLength
        guard let descriptionLength = u32() else { return nil }
        offset += descriptionLength
        offset += 16  // width, height, depth, colours
        guard let dataLength = u32(), offset + dataLength <= block.count, dataLength > 0 else { return nil }
        return (type: UInt32(truncatingIfNeeded: type), data: Data(block[offset..<(offset + dataLength)]))
    }
}
