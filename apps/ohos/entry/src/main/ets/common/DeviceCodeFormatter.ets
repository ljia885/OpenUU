/**
 * Mirrors macOS `DeviceCodeFormatter` (DeviceBookStore.swift) with HarmonyOS PC desktop input hardening:
 * - Normalizes full-width ASCII/digits (`！`..`～`, `０`..`９`) and strips invisible clipboard characters.
 * - Formats pure-digit device codes into 3-digit space-separated groups ("601550599" -> "601 550 599").
 * - Leaves IPs, domains, and `openuu://` tickets cleanly formatted without stray spaces.
 */

function normalizeAsciiAndStripInvisible(raw: string, spaceForSpecialWhitespace: boolean): string {
  if (!raw || raw.length === 0) {
    return '';
  }
  let out = '';
  for (let i = 0; i < raw.length; i++) {
    const code = raw.charCodeAt(i);
    // Strip zero-width / BOM / word-joiner invisible characters
    if (
      code === 0x200B ||
      code === 0x200C ||
      code === 0x200D ||
      code === 0x2060 ||
      code === 0xFEFF
    ) {
      continue;
    }
    // Non-breaking space (\u00A0) and ideographic full-width space (\u3000)
    if (code === 0x00A0 || code === 0x3000) {
      if (spaceForSpecialWhitespace) {
        out += ' ';
      }
      continue;
    }
    // Full-width ASCII variants (！ 0xFF01 .. ～ 0xFF5E, including ０..９) -> half-width ASCII (0x0021 .. 0x007E)
    if (code >= 0xFF01 && code <= 0xFF5E) {
      out += String.fromCharCode(code - 0xFEE0);
      continue;
    }
    out += raw.charAt(i);
  }
  return out;
}

export function sanitizePinInput(raw: string): string {
  if (!raw || raw.length === 0) {
    return '';
  }
  const half = normalizeAsciiAndStripInvisible(raw, false);
  let cleaned = '';
  for (let i = 0; i < half.length; i++) {
    const code = half.charCodeAt(i);
    if (code === 13 || code === 10 || code === 9) {
      continue;
    }
    cleaned += half.charAt(i);
  }
  return cleaned.trim();
}

export function isNineDigitDeviceCode(raw: string): boolean {
  if (!raw || raw.length !== 9) {
    return false;
  }
  for (let i = 0; i < 9; i++) {
    const ch = raw.charCodeAt(i);
    if (ch < 48 || ch > 57) {
      return false;
    }
  }
  return true;
}

export function isDeviceCodeLike(raw: string): boolean {
  const normalized = normalizeAsciiAndStripInvisible(raw, true).trim();
  if (normalized.length === 0) {
    return false;
  }
  for (let i = 0; i < normalized.length; i++) {
    const ch = normalized.charCodeAt(i);
    const isDigit = ch >= 48 && ch <= 57;
    const isSpace = ch === 32 || ch === 9 || ch === 10 || ch === 13;
    if (!isDigit && !isSpace) {
      return false;
    }
  }
  return true;
}

export function formatDeviceCodeInput(raw: string): string {
  if (!raw || raw.length === 0) {
    return '';
  }
  const normalized = normalizeAsciiAndStripInvisible(raw, true);
  const trimmed = normalized.trim();
  if (trimmed.length === 0) {
    return '';
  }
  if (isDeviceCodeLike(trimmed)) {
    let digits = '';
    for (let i = 0; i < trimmed.length; i++) {
      const ch = trimmed.charCodeAt(i);
      if (ch >= 48 && ch <= 57) {
        digits += trimmed.charAt(i);
      }
    }
    if (digits.length === 0) {
      return '';
    }
    const groups: Array<string> = [];
    for (let i = 0; i < digits.length; i += 3) {
      groups.push(digits.substring(i, Math.min(i + 3, digits.length)));
    }
    return groups.join(' ');
  }
  // Non-device-code input (IP, domain, openuu:// ticket): strip stray whitespace
  let compact = '';
  for (let i = 0; i < normalized.length; i++) {
    const ch = normalized.charCodeAt(i);
    if (ch !== 32 && ch !== 9 && ch !== 10 && ch !== 13) {
      compact += normalized.charAt(i);
    }
  }
  return compact;
}

export function formatDeviceCodeDisplay(raw: string): string {
  return formatDeviceCodeInput(raw);
}

export function normalizeTargetForConnect(raw: string): string {
  if (!raw || raw.length === 0) {
    return '';
  }
  const normalized = normalizeAsciiAndStripInvisible(raw, true);
  const trimmed = normalized.trim();
  if (trimmed.length === 0) {
    return '';
  }
  if (isDeviceCodeLike(trimmed)) {
    let digits = '';
    for (let i = 0; i < trimmed.length; i++) {
      const ch = trimmed.charCodeAt(i);
      if (ch >= 48 && ch <= 57) {
        digits += trimmed.charAt(i);
      }
    }
    return digits;
  }

  // Not an IP/domain (`.`), not a URL/ticket (`://`), and not an IPv6 address (`[` or `::`):
  // extract a 9-digit device code cleanly even if pasted with prefix/label text
  // (e.g. "目标设备码: 396 073 328", "Device Code: 396 073 328", or "396-073-328").
  const lower = trimmed.toLowerCase();
  if (
    lower.indexOf('openuu://') < 0 &&
    lower.indexOf('://') < 0 &&
    trimmed.indexOf('.') < 0 &&
    trimmed.indexOf('[') < 0 &&
    trimmed.indexOf('::') < 0
  ) {
    const m = /(?:^|\D)(\d{3}[\s-]*\d{3}[\s-]*\d{3})(?!\d)/.exec(trimmed);
    if (m && m.length > 1 && m[1]) {
      let digits = '';
      const seq = m[1];
      for (let i = 0; i < seq.length; i++) {
        const ch = seq.charCodeAt(i);
        if (ch >= 48 && ch <= 57) {
          digits += seq.charAt(i);
        }
      }
      if (digits.length === 9) {
        return digits;
      }
    }
  }

  // Strip stray CR/LF/TAB from IP:port, domain, or openuu:// ticket
  let compact = '';
  for (let i = 0; i < trimmed.length; i++) {
    const ch = trimmed.charCodeAt(i);
    if (ch !== 13 && ch !== 10 && ch !== 9) {
      compact += trimmed.charAt(i);
    }
  }
  return compact.trim();
}
