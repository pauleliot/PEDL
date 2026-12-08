import { describe, it, expect, beforeAll } from 'vitest';

let C, H, D;
beforeAll(async () => {
  await import('../../shared/detector/classify.js');
  await import('../lib/hls-parser.js');
  await import('../lib/dash-parser.js');
  C = globalThis.SGClassify;
  H = globalThis.SGHls;
  D = globalThis.SGDash;
});

describe('classify', () => {
  it('reconnaît HLS, DASH et progressif', () => {
    expect(C.classify('https://a.com/master.m3u8?token=1')).toBe('hls');
    expect(C.classify('https://a.com/x', 'application/vnd.apple.mpegurl')).toBe('hls');
    expect(C.classify('https://a.com/manifest.mpd')).toBe('dash');
    expect(C.classify('https://a.com/v', 'application/dash+xml; charset=utf-8')).toBe('dash');
    expect(C.classify('https://a.com/film.mp4')).toBe('progressive');
    expect(C.classify('https://a.com/v', 'video/webm')).toBe('progressive');
  });
  it('ignore segments, blob et inconnus', () => {
    expect(C.classify('https://a.com/seg-12.ts')).toBeNull();
    expect(C.classify('https://a.com/chunk.m4s')).toBeNull();
    expect(C.classify('https://a.com/video.mp4?range=0-1000')).toBeNull();
    expect(C.classify('blob:https://a.com/123')).toBeNull();
    expect(C.classify('https://a.com/page.html')).toBeNull();
  });
  it('normalise pour dédoublonner', () => {
    expect(C.normalize('https://a.com/x.m3u8?b=2&a=1#t')).toBe(C.normalize('https://a.com/x.m3u8?a=1&b=2'));
  });
});

const MASTER = `#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",LANGUAGE="fr",NAME="Français",DEFAULT=YES,AUTOSELECT=YES,URI="audio/fr.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",LANGUAGE="en",NAME="English",DEFAULT=NO,URI="audio/en.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",LANGUAGE="fr",NAME="Français",URI="subs/fr.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2",AUDIO="aud",SUBTITLES="subs"
v360/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=5000000,AVERAGE-BANDWIDTH=4500000,RESOLUTION=1920x1080,CODECS="avc1.640028,mp4a.40.2",AUDIO="aud",FRAME-RATE=25
v1080/index.m3u8
`;

const MEDIA = `#EXTM3U
#EXT-X-VERSION:4
#EXT-X-TARGETDURATION:6
#EXT-X-MEDIA-SEQUENCE:10
#EXT-X-KEY:METHOD=AES-128,URI="key.bin"
#EXTINF:6.0,
seg10.ts
#EXTINF:6.0,
seg11.ts
#EXT-X-BYTERANGE:1000@0
#EXTINF:4.5,
big.ts
#EXT-X-BYTERANGE:500
#EXTINF:4.5,
big.ts
#EXT-X-ENDLIST
`;

describe('HLS', () => {
  it('parse un master multi-qualités / multi-audio', () => {
    const r = H.parse(MASTER, 'https://cdn.x/path/master.m3u8');
    expect(r.type).toBe('master');
    expect(r.variants).toHaveLength(2);
    expect(r.variants[0].height).toBe(1080);
    expect(r.variants[0].bandwidth).toBe(4500000);
    expect(r.variants[0].url).toBe('https://cdn.x/path/v1080/index.m3u8');
    expect(r.audios.map(a => a.language)).toEqual(['fr', 'en']);
    expect(r.audios[0].url).toBe('https://cdn.x/path/audio/fr.m3u8');
    expect(r.subtitles).toHaveLength(1);
    expect(r.drm).toBe(false);
  });
  it('parse une playlist media (AES-128, byterange)', () => {
    const r = H.parse(MEDIA, 'https://cdn.x/v/index.m3u8');
    expect(r.type).toBe('media');
    expect(r.segments).toHaveLength(4);
    expect(r.duration).toBeCloseTo(21);
    expect(r.live).toBe(false);
    expect(r.drm).toBe(false);
    expect(r.encrypted).toBe(true);
    expect(r.segments[0].sequence).toBe(10);
    expect(r.segments[0].key.uri).toBe('https://cdn.x/v/key.bin');
    expect(r.segments[2].byterange).toEqual({ offset: 0, length: 1000 });
    expect(r.segments[3].byterange).toEqual({ offset: 1000, length: 500 });
    const iv = H.ivFor(r.segments[1]);
    expect(iv[15]).toBe(11);
  });
  it('détecte la DRM (SAMPLE-AES, FairPlay, Widevine)', () => {
    expect(H.parse('#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://abc",KEYFORMAT="com.apple.streamingkeydelivery"\n#EXTINF:6,\na.ts\n', 'https://x/').drm).toBe(true);
    expect(H.parse('#EXTM3U\n#EXT-X-SESSION-KEY:METHOD=SAMPLE-AES-CTR,KEYFORMAT="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed"\n' + MASTER.slice(8), 'https://x/').drm).toBe(true);
    expect(H.parse('#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="k"\n#EXTINF:6,\na.ts\n', 'https://x/').drm).toBe(false);
  });
});

const MPD = `<?xml version="1.0"?>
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
</MPD>`;

describe('DASH', () => {
  it('parse les durées ISO 8601', () => {
    expect(D.parseDuration('PT1H2M3.5S')).toBeCloseTo(3723.5);
    expect(D.parseDuration('P1DT1S')).toBe(86401);
  });
  it('parse un MPD avec SegmentTemplate, SegmentTimeline et SegmentBase', () => {
    const r = D.parse(MPD, 'https://cdn.y/manifest.mpd');
    expect(r.live).toBe(false);
    expect(r.drm).toBe(false);
    expect(r.duration).toBe(20);
    expect(r.videos.map(v => v.height)).toEqual([1080, 720]);
    const v = r.videos[0];
    expect(v.init.url).toBe('https://cdn.y/dash/v1080/init.mp4');
    expect(v.segments).toHaveLength(5);
    expect(v.segments[0].url).toBe('https://cdn.y/dash/v1080/seg-00001.m4s');
    const fr = r.audios.find(a => a.language === 'fr');
    expect(fr.label).toBe('Français');
    expect(fr.segments).toHaveLength(5);
    expect(fr.segments[1].url).toBe('https://cdn.y/dash/a-fr/192000.m4s');
    const en = r.audios.find(a => a.language === 'en');
    expect(en.segments).toEqual([{ url: 'https://cdn.y/dash/audio-en.mp4', duration: 20 }]);
  });
  it('détecte la DRM (ContentProtection Widevine)', () => {
    const drmMpd = MPD.replace('<Representation id="v720"',
      '<ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed"/><Representation id="v720"');
    const r = D.parse(drmMpd, 'https://cdn.y/manifest.mpd');
    expect(r.drm).toBe(true);
  });
});
