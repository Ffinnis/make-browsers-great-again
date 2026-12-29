'use strict';

const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const test = require('node:test');
const { runInNewContext } = require('node:vm');

const shim = readFileSync(join(__dirname, '../../shell/resources/media/shim.js'), 'utf8');

async function player(host, { vp9 = true, av1 = false, webm = true } = {}) {
  function supported(type) {
    return !/avc|mp4a/.test(type) && (webm || !type.includes('webm'));
  }
  class MediaSource {
    static isTypeSupported(type) { return supported(type); }
  }
  class HTMLMediaElement {
    canPlayType(type) { return supported(type) ? 'probably' : ''; }
  }
  class MediaCapabilities {
    async decodingInfo(config) {
      const type = (config.video || config.audio).contentType;
      return { supported: supported(type), powerEfficient: type.includes('av01') ? av1 : vp9 };
    }
  }
  const mediaCapabilities = new MediaCapabilities();
  runInNewContext(shim, {
    origin: 'https://' + host, MediaSource, HTMLMediaElement, MediaCapabilities,
    navigator: { mediaCapabilities }, SourceBuffer: class {}, Worker: class {}, VideoDecoder: class {},
  });
  await new Promise(resolve => setImmediate(resolve));
  return async (type, expected) => {
    const config = { type: 'media-source', [type.split('/')[0]]: { contentType: type } };
    assert.equal(MediaSource.isTypeSupported(type), expected, type);
    assert.equal(!!new HTMLMediaElement().canPlayType(type), expected, type);
    assert.equal((await mediaCapabilities.decodingInfo(config)).supported, expected, type);
  };
}

const h264 = 'video/mp4; codecs="avc1.640028"';
const av1 = 'video/mp4; codecs="av01.0.08M.08"';

test('YouTube prefers hardware VP9 and keeps AAC for live streams', async () => {
  const check = await player('www.youtube.com');
  await check(h264, false);
  await check(av1, false);
  await check('video/webm; codecs="vp9"', true);
  await check('audio/webm; codecs="opus"', true);
  await check('audio/mp4; codecs="mp4a.40.2"', true);
});

test('YouTube keeps AV1 when VP9 has no hardware advantage', async () => {
  const both = await player('m.youtube.com', { av1: true });
  const neither = await player('www.youtube-nocookie.com', { vp9: false });
  await both(av1, true);
  await neither(av1, true);
});

test('other sites and players without native WebM keep the converter', async () => {
  for (const host of ['x.com', 'notyoutube.com', 'youtube.com.example.org']) {
    const check = await player(host);
    await check(h264, true);
    await check(av1, true);
  }
  const withoutWebM = await player('youtube.com', { webm: false });
  await withoutWebM(h264, true);
});

test('synchronous VideoToolbox capabilities eliminate the YouTube AV1 boot race', async () => {
  function supported(type) {
    return !/avc|mp4a/.test(type);
  }
  class MediaSource {
    static isTypeSupported(type) { return supported(type); }
  }
  class HTMLMediaElement {
    canPlayType(type) { return supported(type) ? 'probably' : ''; }
  }
  class MediaCapabilities {
    async decodingInfo(config) {
      const type = (config.video || config.audio).contentType;
      return { supported: supported(type), powerEfficient: true };
    }
  }
  const mediaCapabilities = new MediaCapabilities();
  runInNewContext(shim, {
    origin: 'https://www.youtube.com',
    __mbgaHwVideo: { vp9: true, av1: false },
    MediaSource, HTMLMediaElement, MediaCapabilities,
    navigator: { mediaCapabilities }, SourceBuffer: class {}, Worker: class {}, VideoDecoder: class {},
  });
  assert.equal(MediaSource.isTypeSupported(av1), false);
  assert.equal(MediaSource.isTypeSupported(h264), false);
  assert.equal(MediaSource.isTypeSupported('video/webm; codecs="vp9"'), true);
});

test('hardware AV1 stays enabled synchronously on M3/M4 Macs', () => {
  function supported(type) {
    return !/avc|mp4a/.test(type);
  }
  class MediaSource {
    static isTypeSupported(type) { return supported(type); }
  }
  class HTMLMediaElement {
    canPlayType(type) { return supported(type) ? 'probably' : ''; }
  }
  runInNewContext(shim, {
    origin: 'https://www.youtube.com',
    __mbgaHwVideo: { vp9: true, av1: true },
    MediaSource, HTMLMediaElement,
    navigator: {}, SourceBuffer: class {}, Worker: class {}, VideoDecoder: class {},
  });
  assert.equal(MediaSource.isTypeSupported(av1), true);
  assert.equal(MediaSource.isTypeSupported(h264), false);
});
