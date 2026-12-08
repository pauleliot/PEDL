import XCTest
@testable import StreamGrab

final class HLSParserTests: XCTestCase {
    let master = """
    #EXTM3U
    #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",LANGUAGE="fr",NAME="Français",DEFAULT=YES,AUTOSELECT=YES,URI="audio/fr.m3u8"
    #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",LANGUAGE="en",NAME="English, original",DEFAULT=NO,URI="audio/en.m3u8"
    #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",LANGUAGE="fr",NAME="Français",URI="subs/fr.m3u8"
    #EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2",AUDIO="aud",SUBTITLES="subs"
    v360/index.m3u8
    #EXT-X-STREAM-INF:BANDWIDTH=5000000,AVERAGE-BANDWIDTH=4500000,RESOLUTION=1920x1080,CODECS="avc1.640028,mp4a.40.2",AUDIO="aud",FRAME-RATE=25
    v1080/index.m3u8
    """

    func testAttributesWithQuotedComma() {
        let a = HLSParser.attributes("CODECS=\"avc1.640028,mp4a.40.2\",BANDWIDTH=5000,NAME=\"A, B\"")
        XCTAssertEqual(a["CODECS"], "avc1.640028,mp4a.40.2")
        XCTAssertEqual(a["BANDWIDTH"], "5000")
        XCTAssertEqual(a["NAME"], "A, B")
    }

    func testMaster() throws {
        guard case .master(let m) = try HLSParser.parse(master, baseURL: URL(string: "https://cdn.x/path/master.m3u8")!) else {
            return XCTFail("master attendu")
        }
        XCTAssertEqual(m.variants.count, 2)
        XCTAssertEqual(m.variants[0].height, 1080)
        XCTAssertEqual(m.variants[0].bandwidth, 5_000_000)
        XCTAssertEqual(m.variants[0].averageBandwidth, 4_500_000)
        XCTAssertEqual(m.variants[0].url.absoluteString, "https://cdn.x/path/v1080/index.m3u8")
        XCTAssertEqual(m.audios.map(\.language), ["fr", "en"])
        XCTAssertEqual(m.audios[1].name, "English, original")
        XCTAssertEqual(m.audios[0].url?.absoluteString, "https://cdn.x/path/audio/fr.m3u8")
        XCTAssertEqual(m.subtitles.count, 1)
        XCTAssertFalse(m.isDRM)
    }

    func testMediaAES128AndByteRange() throws {
        let text = """
        #EXTM3U
        #EXT-X-TARGETDURATION:6
        #EXT-X-MEDIA-SEQUENCE:10
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin"
        #EXTINF:6.0,
        seg10.ts
        #EXT-X-BYTERANGE:1000@0
        #EXTINF:4.5,
        big.ts
        #EXT-X-BYTERANGE:500
        #EXTINF:4.5,
        big.ts
        #EXT-X-ENDLIST
        """
        guard case .media(let m) = try HLSParser.parse(text, baseURL: URL(string: "https://cdn.x/v/index.m3u8")!) else {
            return XCTFail("media attendu")
        }
        XCTAssertEqual(m.segments.count, 3)
        XCTAssertEqual(m.duration, 15, accuracy: 0.001)
        XCTAssertFalse(m.isDRM)
        XCTAssertFalse(m.isLive)
        XCTAssertEqual(m.segments[0].sequence, 10)
        XCTAssertEqual(m.segments[0].keyURL?.absoluteString, "https://cdn.x/v/key.bin")
        XCTAssertEqual(m.segments[1].byteRange, ByteRange(offset: 0, length: 1000))
        XCTAssertEqual(m.segments[2].byteRange, ByteRange(offset: 1000, length: 500))
    }

    func testDRMDetection() throws {
        let fairplay = "#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://abc\",KEYFORMAT=\"com.apple.streamingkeydelivery\"\n#EXTINF:6,\na.ts\n"
        guard case .media(let m) = try HLSParser.parse(fairplay, baseURL: URL(string: "https://x/")!) else { return XCTFail() }
        XCTAssertTrue(m.isDRM)

        let widevineMaster = "#EXTM3U\n#EXT-X-SESSION-KEY:METHOD=SAMPLE-AES-CTR,KEYFORMAT=\"urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed\"\n#EXT-X-STREAM-INF:BANDWIDTH=1\nv.m3u8\n"
        guard case .master(let mm) = try HLSParser.parse(widevineMaster, baseURL: URL(string: "https://x/")!) else { return XCTFail() }
        XCTAssertTrue(mm.isDRM)

        let aes = "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"k\"\n#EXTINF:6,\na.ts\n"
        guard case .media(let a) = try HLSParser.parse(aes, baseURL: URL(string: "https://x/")!) else { return XCTFail() }
        XCTAssertFalse(a.isDRM)
    }

    func testRejectsNonPlaylist() {
        XCTAssertThrowsError(try HLSParser.parse("<html>", baseURL: URL(string: "https://x/")!))
    }
}

final class DASHParserTests: XCTestCase {
    let mpd = """
    <?xml version="1.0"?>
    <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT0M20S" minBufferTime="PT2S">
      <BaseURL>https://cdn.y/dash/</BaseURL>
      <Period>
        <AdaptationSet mimeType="video/mp4" contentType="video">
          <SegmentTemplate timescale="1000" duration="4000" startNumber="1" initialization="$RepresentationID$/init.mp4" media="$RepresentationID$/seg-$Number%05d$.m4s"/>
          <Representation id="v720" bandwidth="3000000" width="1280" height="720" codecs="avc1.64001f"/>
          <Representation id="v1080" bandwidth="6000000" width="1920" height="1080" codecs="avc1.640028"/>
        </AdaptationSet>
        <AdaptationSet mimeType="audio/mp4" lang="fr">
          <Label>Français</Label>
          <SegmentTemplate timescale="48000" initialization="a-fr/init.mp4" media="a-fr/$Time$.m4s">
            <SegmentTimeline><S t="0" d="192000" r="4"/></SegmentTimeline>
          </SegmentTemplate>
          <Representation id="afr" bandwidth="128000" codecs="mp4a.40.2"/>
        </AdaptationSet>
        <AdaptationSet mimeType="audio/mp4" lang="en">
          <Representation id="aen" bandwidth="128000" codecs="mp4a.40.2">
            <BaseURL>audio-en.mp4</BaseURL>
            <SegmentBase indexRange="800-1500"/>
          </Representation>
        </AdaptationSet>
      </Period>
    </MPD>
    """

    func testDuration() {
        XCTAssertEqual(DASHParser.duration("PT1H2M3.5S"), 3723.5, accuracy: 0.001)
        XCTAssertEqual(DASHParser.duration("P1DT1S"), 86401, accuracy: 0.001)
    }

    func testTemplate() {
        XCTAssertEqual(DASHParser.fillTemplate("$RepresentationID$/seg-$Number%05d$-$Time$.m4s$$", id: "v1", bandwidth: 10, number: 42, time: 9000),
                       "v1/seg-00042-9000.m4s$")
    }

    func testParse() throws {
        let m = try DASHParser.parse(data: Data(mpd.utf8), url: URL(string: "https://cdn.y/manifest.mpd")!)
        XCTAssertFalse(m.isLive)
        XCTAssertFalse(m.isDRM)
        XCTAssertEqual(m.duration, 20)
        XCTAssertEqual(m.videos.map(\.height), [1080, 720])
        let v = m.videos[0]
        XCTAssertEqual(v.initSegment?.url.absoluteString, "https://cdn.y/dash/v1080/init.mp4")
        XCTAssertEqual(v.segments.count, 5)
        XCTAssertEqual(v.segments[0].url.absoluteString, "https://cdn.y/dash/v1080/seg-00001.m4s")
        let fr = try XCTUnwrap(m.audios.first { $0.language == "fr" })
        XCTAssertEqual(fr.label, "Français")
        XCTAssertEqual(fr.segments.count, 5)
        XCTAssertEqual(fr.segments[1].url.absoluteString, "https://cdn.y/dash/a-fr/192000.m4s")
        let en = try XCTUnwrap(m.audios.first { $0.language == "en" })
        XCTAssertEqual(en.segments.map(\.url.absoluteString), ["https://cdn.y/dash/audio-en.mp4"])
    }

    func testDRM() throws {
        let drm = mpd.replacingOccurrences(of: "<Representation id=\"v720\"",
                                           with: "<ContentProtection schemeIdUri=\"urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed\"/><Representation id=\"v720\"")
        let m = try DASHParser.parse(data: Data(drm.utf8), url: URL(string: "https://cdn.y/manifest.mpd")!)
        XCTAssertTrue(m.isDRM)
        XCTAssertTrue(m.videos.allSatisfy(\.isDRM))
    }
}
