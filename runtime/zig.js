// Zig standard library & Lyn helpers available in browser-compiled expressions & handlers.
// Tree-shaken per page into __pe.zig.extend(...) via runtime/dist/zig.json. Here `php` is __pe.zig itself.
//
// They do what the server's Zig does with the same data (tests/parity_test.zig checks it):
//  - a map (a JSON object: std.json.ObjectMap, std.json.ArrayHashMap, a struct) keeps its keys in the order the
//    server wrote them, integer-like ones ("10", "2") included, and its keys are strings, as in Zig;
//  - strings are measured, searched and sliced in UTF-8 bytes, as []const u8 is;
//  - case changes and whitespace are ASCII (std.ascii), and strings sort by bytes (std.mem.order);
//  - numbers print and round as std.fmt and @round do.
(({ php, global, raw, isPlainObject, isArrayLike, valuesOf, entriesOf, keysOf, utf8Length, ownKeys, toJson, parseJson }) => {
  function padStr(str, width, ch, left) {
    const len = utf8Length(str);
    if (!width || len >= width) return str;
    const fill = ch.repeat(width - len);
    return left ? str + fill : fill + str;
  }

  /** s's UTF-8 bytes. */
  function utf8Bytes(s) {
    return new TextEncoder().encode(s);
  }

  /** The bytes [start, end) of s, as s[start..end] in Zig (a cut UTF-8 sequence reads as U+FFFD). */
  function byteSlice(s, start, end) {
    const b = utf8Bytes(s);
    return new TextDecoder().decode(b.subarray(start, end === undefined ? b.length : end));
  }

  /** The byte index of needle in s, or -1 (std.mem.indexOf). */
  function byteIndexOf(s, needle) {
    const idx = s.indexOf(needle);
    return idx === -1 ? -1 : utf8Length(s.slice(0, idx));
  }

  /** std.ascii.whitespace, which std.mem.trim is given to trim whitespace. */
  function isAsciiSpace(c) {
    return c === ' ' || c === '\t' || c === '\n' || c === '\r' || c === '\x0b' || c === '\x0c';
  }

  /** Strips the characters of chars (ASCII whitespace by default) from the start and/or the end of str. */
  function trimSet(str, chars, start, end) {
    const strip = chars === undefined ? isAsciiSpace : ((set) => (c) => set.has(c))(new Set(String(chars)));
    let a = 0, b = str.length;
    if (start) while (a < b && strip(str[a])) a++;
    if (end) while (b > a && strip(str[b - 1])) b--;
    return str.slice(a, b);
  }

  /** Strings in UTF-8 byte order (std.mem.order): UTF-16 order, with surrogates moved above U+E000..U+FFFF. */
  function byteOrder(a, b) {
    const n = Math.min(a.length, b.length);
    for (let i = 0; i < n; i++) {
      let x = a.charCodeAt(i);
      let y = b.charCodeAt(i);
      if (x === y) continue;
      if (x >= 0xd800 && y >= 0xd800) {
        x += x >= 0xe000 ? -0x800 : 0x2000;
        y += y >= 0xe000 ? -0x800 : 0x2000;
      }
      return x < y ? -1 : 1;
    }
    return a.length - b.length;
  }

  /** A number as std.fmt's {d} writes it: decimal digits, never an exponent ("0.0000001", "-0", "inf"). */
  function decimal(v) {
    const n = Number(v);
    if (Number.isNaN(n)) return 'nan';
    if (!Number.isFinite(n)) return n > 0 ? 'inf' : '-inf';
    if (Object.is(n, -0)) return '-0';
    const [mant, e] = n.toExponential().split('e');
    return shift(mant, Number(e));
  }

  /** The decimal digits of mantissa ("-1.25") times 10^exp, without an exponent. */
  function shift(mant, exp) {
    const neg = mant[0] === '-';
    const digits = mant.replace(/^-/, '').replace('.', '');
    const point = 1 + exp; // digits before the point
    let out;
    if (point <= 0) out = '0.' + '0'.repeat(-point) + digits;
    else if (point >= digits.length) out = digits + '0'.repeat(point - digits.length);
    else out = digits.slice(0, point) + '.' + digits.slice(point);
    return (neg ? '-' : '') + out;
  }

  /** v with `places` decimals as std.fmt's {d:.N}: its shortest digits rounded half away from zero (2.675 -> "2.68"). */
  function fixed(v, places) {
    const n = Number(v);
    if (!Number.isFinite(n)) return decimal(n);
    const neg = n < 0 || Object.is(n, -0);
    const [mant, e] = Math.abs(n).toExponential().split('e');
    const digits = mant.replace('.', '').split('').map(Number);
    let point = 1 + Number(e); // digits before the point
    const keep = point + places; // digits kept
    if (keep < 0) return (neg ? '-' : '') + (places > 0 ? '0.' + '0'.repeat(places) : '0');
    let kept = digits.slice(0, keep);
    while (kept.length < keep) kept.push(0);
    if (digits[keep] >= 5) {
      let i = kept.length - 1;
      while (i >= 0 && kept[i] === 9) kept[i--] = 0;
      if (i >= 0) kept[i]++;
      else { kept.unshift(1); point++; }
    }
    while (point <= 0) { kept.unshift(0); point++; } // 0.05 -> digits after a leading 0
    const whole = kept.slice(0, point).join('') || '0';
    const frac = kept.slice(point).join('');
    return (neg ? '-' : '') + whole + (places > 0 ? '.' + frac : '');
  }

  /** An integer as std.fmt writes it in base radix: a sign, then the digits ("-ff"). */
  function inBase(v, radix, upper) {
    const n = Math.trunc(Number(v) || 0);
    const out = n.toString(radix);
    return upper ? out.toUpperCase() : out;
  }

  function zState() {
    // Not just any value: an element with id="__lynZ" is window.__lynZ until something is assigned there
    const z = global.__lynZ;
    if (!z || Object.getPrototypeOf(z) !== Object.prototype) {
      global.__lynZ = {
        layers: { base: 0, sticky: 100, dropdown: 200, overlay: 300, drawer: 400, modal: 500, popover: 600, toast: 700, tooltip: 800 },
        stacks: {}
      };
    }
    return global.__lynZ;
  }

  function permList() {
    if (Array.isArray(global.__lyn_permissions)) return global.__lyn_permissions;
    if (typeof document !== 'undefined' && typeof document.querySelector === 'function') {
      const meta = document.querySelector('meta[name="lyn-permissions"]');
      const rawVal = meta ? (meta.getAttribute('content') || '') : '';
      if (global.__lyn_perm_raw === rawVal && Array.isArray(global.__lyn_perm_cache)) {
        return global.__lyn_perm_cache;
      }
      global.__lyn_perm_raw = rawVal;
      try {
        const parsed = rawVal ? JSON.parse(rawVal) : [];
        global.__lyn_perm_cache = Array.isArray(parsed) ? parsed : [];
        return global.__lyn_perm_cache;
      } catch (_) {
        global.__lyn_perm_cache = [];
        return [];
      }
    }
    return [];
  }

  function permMatch(grant, needle) {
    if (grant === '*' || grant === needle) return true;
    if (grant.endsWith('.*')) {
      const prefix = grant.slice(0, -1);
      return needle.startsWith(prefix);
    }
    if (grant.endsWith(':*')) {
      const prefix = grant.slice(0, -1);
      return needle.startsWith(prefix);
    }
    return false;
  }

  return {
    // --- Core / Slice / Collection helpers
    len(v) {
      if (v === null || v === undefined) return 0;
      if (typeof v === 'string') return utf8Length(v);
      const r = raw(v);
      if (Array.isArray(r)) return r.length;
      if (isPlainObject(r)) return Object.keys(r).length;
      return 0;
    },
    eql(a, b) {
      const ra = raw(a) ?? null, rb = raw(b) ?? null;
      if (ra === rb) return true;
      if (Array.isArray(ra) || Array.isArray(rb)) {
        if (!Array.isArray(ra) || !Array.isArray(rb) || ra.length !== rb.length) return false;
        for (let i = 0; i < ra.length; i++) if (!php.eql(ra[i], rb[i])) return false;
        return true;
      }
      if (isPlainObject(ra) && isPlainObject(rb)) {
        // Maps: the same keys with equal values, in any order
        const ka = Object.keys(ra);
        if (ka.length !== Object.keys(rb).length) return false;
        for (const k of ka) if (!Object.prototype.hasOwnProperty.call(rb, k) || !php.eql(ra[k], rb[k])) return false;
        return true;
      }
      return false;
    },
    append(slice, ...items) {
      const r = raw(slice);
      const base = Array.isArray(r) ? r.slice() : [];
      base.push(...items);
      return base;
    },
    slice(v, start, end) {
      if (typeof v === 'string') return byteSlice(v, start, end);
      const r = raw(v);
      if (Array.isArray(r)) return r.slice(start, end);
      return [];
    },
    concat(a, b) {
      const ra = raw(a), rb = raw(b);
      if (Array.isArray(ra)) return ra.concat(Array.isArray(rb) ? rb : [rb]);
      return String(ra ?? '') + String(rb ?? '');
    },
    filter(arr, fn) {
      return valuesOf(arr).filter((item, idx) => Boolean(fn(item, idx)));
    },
    map(arr, fn) {
      return valuesOf(arr).map((item, idx) => fn(item, idx));
    },
    find(arr, fn) {
      const found = valuesOf(arr).find((item, idx) => Boolean(fn(item, idx)));
      return found === undefined ? null : found;
    },
    any(arr, fn) {
      return valuesOf(arr).some((item, idx) => Boolean(fn(item, idx)));
    },
    all(arr, fn) {
      return valuesOf(arr).every((item, idx) => Boolean(fn(item, idx)));
    },
    count(arr, fn) {
      const vals = valuesOf(arr);
      if (typeof fn !== 'function') return vals.length;
      let n = 0;
      for (let i = 0; i < vals.length; i++) if (fn(vals[i], i)) n++;
      return n;
    },
    sum(arr) {
      let total = 0;
      for (const x of valuesOf(arr)) total += Number(x) || 0;
      return total;
    },
    sumBy(arr, fn) {
      let total = 0;
      for (const x of valuesOf(arr)) total += Number(typeof fn === 'function' ? fn(x) : (x && x[fn])) || 0;
      return total;
    },
    sort(arr, fn) {
      const copy = valuesOf(arr).slice();
      if (typeof fn === 'function') return copy.sort(fn);
      return copy.sort((a, b) => (typeof a === 'number' && typeof b === 'number' ? a - b : byteOrder(String(a), String(b))));
    },
    reverse(arr) {
      return valuesOf(arr).slice().reverse();
    },
    unique(arr) {
      const out = [];
      const seen = new Set(); // scalars: 1 and "1" stay two
      for (const item of valuesOf(arr)) {
        if (item !== null && typeof item === 'object') {
          if (!out.some((x) => x !== null && typeof x === 'object' && php.eql(x, item))) out.push(item);
        } else if (!seen.has(item)) {
          seen.add(item);
          out.push(item);
        }
      }
      return out;
    },
    range(start, end, step) {
      const s = step || 1;
      const out = [];
      if (s > 0) for (let i = start; i < end; i += s) out.push(i);
      else if (s < 0) for (let i = start; i > end; i += s) out.push(i);
      return out;
    },
    keys(obj) {
      const r = raw(obj);
      return Array.isArray(r) ? keysOf(r) : isPlainObject(r) ? ownKeys(r) : []; // a map's keys are strings, in order
    },
    values(obj) {
      return valuesOf(obj);
    },
    entries(obj) {
      const r = raw(obj);
      return Array.isArray(r) ? entriesOf(r) : isPlainObject(r) ? ownKeys(r).map((k) => [k, r[k]]) : [];
    },
    removeAt(arr, idx) {
      const copy = valuesOf(arr).slice();
      if (idx >= 0 && idx < copy.length) copy.splice(idx, 1);
      return copy;
    },

    // --- String helpers (std.mem / std.ascii / std.fmt equivalents)
    trim(s, chars) {
      return trimSet(String(s ?? ''), chars, true, true);
    },
    trimLeft(s, chars) {
      return trimSet(String(s ?? ''), chars, true, false);
    },
    trimRight(s, chars) {
      return trimSet(String(s ?? ''), chars, false, true);
    },
    toLower(s) {
      return String(s ?? '').replace(/[A-Z]+/g, (m) => m.toLowerCase()); // ASCII only, as std.ascii.lowerString
    },
    toUpper(s) {
      return String(s ?? '').replace(/[a-z]+/g, (m) => m.toUpperCase());
    },
    capitalize(s) {
      const str = String(s ?? '');
      return str.length ? str[0].replace(/[a-z]/, (c) => c.toUpperCase()) + str.slice(1) : '';
    },
    startsWith(haystack, needle) {
      return String(haystack ?? '').startsWith(String(needle ?? ''));
    },
    endsWith(haystack, needle) {
      return String(haystack ?? '').endsWith(String(needle ?? ''));
    },
    contains(haystack, needle) {
      const r = raw(haystack);
      if (Array.isArray(r)) return r.some((x) => php.eql(x, needle));
      return String(r ?? '').includes(String(needle ?? ''));
    },
    indexOf(haystack, needle) {
      const r = raw(haystack);
      if (Array.isArray(r)) {
        const idx = r.findIndex((x) => php.eql(x, needle));
        return idx === -1 ? null : idx;
      }
      const idx = byteIndexOf(String(r ?? ''), String(needle ?? ''));
      return idx === -1 ? null : idx;
    },
    split(s, delim) {
      return String(s ?? '').split(String(delim ?? ''));
    },
    join(arr, sep) {
      return valuesOf(arr).map((x) => String(x ?? '')).join(String(sep ?? ''));
    },
    replace(s, needle, replacement) {
      return String(s ?? '').split(String(needle ?? '')).join(String(replacement ?? ''));
    },
    repeat(s, n) {
      return String(s ?? '').repeat(Math.max(0, Math.trunc(Number(n) || 0)));
    },
    substr(s, start, length) {
      const str = String(s ?? '');
      const n = utf8Length(str);
      const st = start < 0 ? Math.max(0, n + start) : start;
      return length === undefined ? byteSlice(str, st) : byteSlice(str, st, st + Math.max(0, length));
    },
    padLeft(s, width, ch) {
      return padStr(String(s ?? ''), width, ch || ' ', false);
    },
    padRight(s, width, ch) {
      return padStr(String(s ?? ''), width, ch || ' ', true);
    },
    slugify(s) {
      return String(s ?? '').toLowerCase().trim().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '');
    },

    // --- Formatting & Parsing (std.fmt equivalents)
    fmt(template, ...args) {
      // std.fmt: {s} {d} {x} {X} {b} {o} {any}, then :[fill][<^>][width][.precision]; {{ and }} are braces
      let i = 0;
      return String(template ?? '').replace(/\{\{|\}\}|\{([^{}]*)\}/g, (match, spec) => {
        if (match === '{{') return '{';
        if (match === '}}') return '}';
        const m = /^([a-zA-Z]*)(?::(?:([^<^>]?)([<^>]))?(\d+)?(?:\.(\d+))?)?$/.exec(spec) || /^()()()()\.(\d+)$/.exec(spec);
        if (!m || i >= args.length) return match;
        const [, kind, fill, align, width, prec] = m;
        const v = args[i++];
        let out;
        if (typeof v === 'number' && (kind === 'x' || kind === 'X')) out = inBase(v, 16, kind === 'X');
        else if (typeof v === 'number' && kind === 'b') out = inBase(v, 2);
        else if (typeof v === 'number' && kind === 'o') out = inBase(v, 8);
        else if (typeof v === 'number') out = prec !== undefined ? fixed(v, Number(prec)) : decimal(v);
        else if (v === null || v === undefined) out = kind === 'any' ? 'null' : '';
        else out = String(v);
        const pad = Number(width || 0) - utf8Length(out);
        if (pad <= 0) return out;
        const ch = fill || ' ';
        const side = align || (typeof v === 'number' ? '>' : '<'); // numbers right, the rest left
        if (side === '<') return out + ch.repeat(pad);
        if (side === '>') return ch.repeat(pad) + out;
        return ch.repeat(Math.floor(pad / 2)) + out + ch.repeat(Math.ceil(pad / 2));
      });
    },
    formatNumber(val, decimals) {
      const n = Number(val) || 0;
      const d = decimals === undefined ? 0 : Math.max(0, Math.trunc(decimals));
      const fixed = n.toFixed(d);
      const parts = fixed.split('.');
      parts[0] = parts[0].replace(/\B(?=(\d{3})+(?!\d))/g, ',');
      return parts.join('.');
    },
    parseInt(s, radix) {
      // std.fmt.parseInt(i64, s, radix) catch 0: the whole string (trimmed), a sign, digits with _ between them
      const base = radix || 10;
      const str = trimSet(String(s ?? ''), undefined, true, true);
      const m = /^([+-]?)([0-9a-zA-Z]+(?:_[0-9a-zA-Z]+)*)$/.exec(str);
      if (!m || base < 2 || base > 36) return 0;
      let n = 0n;
      for (const c of m[2].replace(/_/g, '').toLowerCase()) {
        const d = parseInt(c, 36);
        if (d >= base) return 0;
        n = n * BigInt(base) + BigInt(d);
      }
      if (m[1] === '-') n = -n;
      if (n > 9223372036854775807n || n < -9223372036854775808n) return 0; // error.Overflow
      return Number(n);
    },
    parseFloat(s) {
      // std.fmt.parseFloat(f64, s) catch 0: the whole string (trimmed); inf and nan too
      const str = trimSet(String(s ?? ''), undefined, true, true);
      if (/^[+-]?(inf|infinity)$/i.test(str)) return str[0] === '-' ? -Infinity : Infinity;
      if (/^[+-]?nan$/i.test(str)) return NaN;
      // Hexadecimal, as Zig reads it: 0x10, 0x1.8p1, 0x.8 (digits, then a binary exponent)
      const hex = /^([+-]?)0[xX]([0-9a-fA-F]+(?:_[0-9a-fA-F]+)*)?(?:\.([0-9a-fA-F]+(?:_[0-9a-fA-F]+)*)?)?(?:[pP]([+-]?\d+(?:_\d+)*))?$/.exec(str);
      if (hex) {
        const whole = (hex[2] || '').replace(/_/g, '');
        const frac = (hex[3] || '').replace(/_/g, '');
        if (whole === '' && frac === '') return 0;
        const n = Number(BigInt('0x' + (whole + frac || '0'))) * Math.pow(2, Number((hex[4] || '0').replace(/_/g, '')) - 4 * frac.length);
        return hex[1] === '-' ? -n : n;
      }
      if (!/^[+-]?(\d+(_\d+)*(\.(\d+(_\d+)*)?)?|\.\d+(_\d+)*)([eE][+-]?\d+(_\d+)*)?$/.test(str)) return 0;
      return Number(str.replace(/_/g, ''));
    },
    parseIntStrict(s, radix) {
      // std.fmt.parseInt(i64, s, radix) in browser code: throws where Zig returns an error, so `catch` works
      const str = String(s ?? '');
      const base = radix === undefined ? 10 : radix;
      let body = str, neg = false;
      if (body[0] === '+' || body[0] === '-') {
        neg = body[0] === '-';
        body = body.slice(1);
      }
      let b = base;
      if (b === 0) {
        const pre = /^0([xob])/i.exec(body);
        b = pre ? { x: 16, o: 8, b: 2 }[pre[1].toLowerCase()] : 10;
        if (pre) body = body.slice(2);
      }
      if (b < 2 || b > 36 || !/^[0-9a-zA-Z]+(?:_[0-9a-zA-Z]+)*$/.test(body)) throw new Error('InvalidCharacter');
      let n = 0n;
      for (const c of body.replace(/_/g, '').toLowerCase()) {
        const d = parseInt(c, 36);
        if (d >= b) throw new Error('InvalidCharacter');
        n = n * BigInt(b) + BigInt(d);
      }
      if (neg) n = -n;
      if (n > 9223372036854775807n || n < -9223372036854775808n) throw new Error('Overflow');
      return Number(n);
    },
    parseFloatStrict(s) {
      // std.fmt.parseFloat(f64, s) in browser code: throws on what Zig rejects (no spaces allowed)
      const str = String(s ?? '');
      if (str === '' || str !== str.trim()) throw new Error('InvalidCharacter');
      const n = php.parseFloat(str);
      if (n === 0 && !/^[+-]?(0[xX])?[0._]*([eEpP][+-]?[\d_]*)?$/.test(str)) throw new Error('InvalidCharacter');
      return n;
    },
    eqlIgnoreCase(a, b) {
      // std.ascii.eqlIgnoreCase: ASCII letters only
      return php.toLower(String(a ?? '')) === php.toLower(String(b ?? ''));
    },
    concatAll(parts) {
      // std.mem.concat(allocator, T, &.{ a, b, c })
      const list = valuesOf(parts);
      if (list.some((x) => Array.isArray(raw(x)))) return [].concat(...list.map((x) => raw(x)));
      return list.map((x) => String(x ?? '')).join('');
    },
    str(v) {
      return typeof v === 'number' ? decimal(v) : String(v ?? ''); // numbers as {d}
    },
    int(v) {
      return Math.trunc(Number(v) || 0);
    },
    float(v) {
      return Number(v) || 0;
    },
    bool(v) {
      return Boolean(v);
    },

    // --- Math (std.math equivalents)
    min(...vals) {
      return vals.length ? Math.min(...vals.map(Number)) : 0;
    },
    max(...vals) {
      return vals.length ? Math.max(...vals.map(Number)) : 0;
    },
    abs(v) {
      return Math.abs(Number(v) || 0);
    },
    floor(v) {
      return Math.floor(Number(v) || 0);
    },
    ceil(v) {
      return Math.ceil(Number(v) || 0);
    },
    round(v, decimals) {
      // @round: halves away from zero (-2.5 is -3)
      const n = Number(v) || 0;
      if (!decimals) return Math.sign(n) * Math.round(Math.abs(n));
      return Number(fixed(n, decimals));
    },
    sqrt(v) {
      return Math.sqrt(Number(v) || 0);
    },
    pow(a, b) {
      return Math.pow(Number(a) || 0, Number(b) || 0);
    },
    clamp(v, lo, hi) {
      return Math.min(Number(hi), Math.max(Number(lo), Number(v) || 0));
    },

    // --- JSON & URL
    jsonStringify(v) {
      // Maps' keys in their order; -0 as std.json writes it (JSON.stringify writes 0), NaN and ±inf as null
      let negZero = false;
      const mark = '\u0000lyn-0:' + Math.random().toString(36).slice(2);
      const text = toJson(raw(v), undefined, (k, x) => (Object.is(x, -0) ? ((negZero = true), mark) : x));
      return negZero ? text.split(JSON.stringify(mark)).join('-0') : text;
    },
    jsonParse(s) {
      try { return parseJson(String(s ?? 'null')); } catch (_) { return null; }
    },
    urlEncode(s) {
      return encodeURIComponent(String(s ?? ''));
    },
    urlDecode(s) {
      // As the server decodes a query string: + is a space, each valid %XX is a byte and anything else stays as it
      // is ('%E2%82%AC%zz' is '€%zz'); bytes that aren't UTF-8 read as U+FFFD, where Zig keeps them
      const bytes = [];
      for (const b of utf8Bytes(String(s ?? ''))) bytes.push(b);
      const out = [];
      for (let i = 0; i < bytes.length; i++) {
        const c = bytes[i];
        if (c === 0x2b) {
          out.push(0x20);
        } else if (c === 0x25 && i + 2 < bytes.length && /^[0-9a-fA-F]{2}$/.test(String.fromCharCode(bytes[i + 1], bytes[i + 2]))) {
          out.push(parseInt(String.fromCharCode(bytes[i + 1], bytes[i + 2]), 16));
          i += 2;
        } else {
          out.push(c);
        }
      }
      return new TextDecoder().decode(new Uint8Array(out));
    },

    // --- Semantic Z-Index Layer Manager (parity with src/ui/zindex.zig)
    zIndex(layer, offset) {
      const st = zState();
      const base = st.layers[String(layer || 'base').toLowerCase()] ?? 0;
      return base + (Number(offset) || 0);
    },
    zIndexNext(layer) {
      const st = zState();
      const key = String(layer || 'modal').toLowerCase();
      const base = st.layers[key] ?? 500;
      const cur = st.stacks[key] || 0;
      st.stacks[key] = cur + 1;
      return base + cur + 1;
    },
    zIndexCurrent(layer) {
      const st = zState();
      const key = String(layer || 'modal').toLowerCase();
      const base = st.layers[key] ?? 500;
      return base + (st.stacks[key] || 0);
    },
    zIndexRelease(layer) {
      const st = zState();
      const key = String(layer || 'modal').toLowerCase();
      if (st.stacks[key] > 0) st.stacks[key]--;
      return (st.layers[key] ?? 500) + (st.stacks[key] || 0);
    },

    // --- Granular RBAC Permission Objects (SSR + browser parity)
    isAllowed(permission) {
      const wanted = String(permission ?? '').split(/[|,]/).map((s) => s.trim()).filter(Boolean);
      if (wanted.length === 0) return false;
      const grants = permList();
      if (grants.length === 0) return false;
      for (const needle of wanted) {
        for (const grant of grants) {
          if (permMatch(String(grant), needle)) return true;
        }
      }
      return false;
    },
    is_allowed(permission) {
      return php.isAllowed(permission);
    },
    pagePath() {
      return typeof global.location !== 'undefined' ? (global.location.pathname || '/') : '/';
    }
  };
});
