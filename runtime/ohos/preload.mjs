// The product host's sole --import. Install the OS-child-process boundary before
// dependencies can capture builtin aliases. Keep sequential dynamic imports:
// network bootstrap must finish before publication's dependencies are evaluated.
// libnode.so is built with small-icu (runtime/ohos/node/build-node.py): the
// native Intl.Segmenter.prototype.segment() dereferences a null ICU break
// iterator and SIGSEGVs (nodejs/node#51752). Install a pure-JS fallback before
// any dependency captures the constructor; full-ICU builds keep the native one.
if (process.config.variables.icu_small || typeof Intl.Segmenter !== 'function') {
  const GRAPHEMES = /\r\n|[\u{1F1E6}-\u{1F1FF}]{2}|[\s\S](?:(?:\p{M}|\p{Emoji_Modifier}|[\uFE00-\uFE0F]|\u200D[\s\S])*)/gu;
  const WORDS = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]|[\p{L}\p{N}_\p{M}]+(?:['\u2019][\p{L}\p{N}_\p{M}]+)*|\s+|[^\s\p{L}\p{N}_\p{M}]/gu;
  const SENTENCES = /[^.!?\u3002\uFF01\uFF1F\n]*(?:[.!?\u3002\uFF01\uFF1F]+["'\u201D\u2019)\]\u3011\u300D\u300F]*|\n+)\s*|[^.!?\u3002\uFF01\uFF1F\n]+|\s+/gu;
  const split = (pattern, text) => {
    pattern.lastIndex = 0;
    const parts = [];
    for (let match; (match = pattern.exec(text)) !== null;) {
      if (match[0].length === 0) pattern.lastIndex += 1;
      else parts.push(match[0]);
    }
    return parts;
  };
  class Segmenter {
    #granularity;
    #locale;
    constructor(locales, options) {
      this.#locale = typeof locales === 'string' && locales ? locales
        : Array.isArray(locales) && typeof locales[0] === 'string' && locales[0] ? locales[0] : 'en';
      const granularity = options?.granularity;
      this.#granularity = granularity === 'word' || granularity === 'sentence' ? granularity : 'grapheme';
    }
    resolvedOptions() {
      return { locale: this.#locale, granularity: this.#granularity };
    }
    segment(input) {
      const text = String(input);
      const pattern = this.#granularity === 'word' ? WORDS : this.#granularity === 'sentence' ? SENTENCES : GRAPHEMES;
      const segments = [];
      let index = 0;
      for (const part of split(pattern, text)) {
        const segment = { segment: part, index, input: text };
        if (this.#granularity === 'word') segment.isWordLike = /[\p{L}\p{N}_]/u.test(part);
        segments.push(segment);
        index += part.length;
      }
      return {
        [Symbol.iterator]: () => segments[Symbol.iterator](),
        containing: (position) => segments.find(segment =>
          position >= segment.index && position < segment.index + segment.segment.length)
      };
    }
  }
  Object.defineProperty(Intl, 'Segmenter', { value: Segmenter, writable: true, enumerable: false, configurable: true });
}

await import('./process/child-process.mjs');
const { installProcessGrantAuthority } = await import('./process/files/process-authority.mjs');
installProcessGrantAuthority();
await import('./process/files/workspace-paths.mjs');
await import('./process/files/workspace-edit.mjs');
await import('./linux/host-paths.mjs');
await import('./net/dsh-preload.mjs');
await import('./publication/preload.mjs');
await import('./image/preload.mjs');
await import('./plugins/preload.mjs');
// Import local-web-preload before the Worker path sandbox installs: a Worker inherits this sole
// --import, and after node-worker-preload installs its fs hooks, ESM resolution of a preload file
// outside the workspace roots (e.g. this runtime tree) would be denied (OHOS_SANDBOX_DENIED).
await import('./local-web-preload.mjs');
await import('./process/node-worker-preload.mjs');
