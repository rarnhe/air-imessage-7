import { manifest as m, ipa, deb, syncManifest } from './manifest.ts';
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import zlib from 'node:zlib';

const REPO_ROOT = path.resolve(fileURLToPath(new URL('..', import.meta.url)));
const DIST_DIR = path.join(REPO_ROOT, 'dist');
const IPA_PATH = path.join(DIST_DIR, ipa);
const DEB_PATH = path.join(DIST_DIR, deb);
const INSTALL_SCRIPT_PATH = path.join(DIST_DIR, 'install-ipa-deb.ts');

const MH_MAGIC_64 = 0xfeedfacf;
const CPU_TYPE_ARM64 = 0x0100000c;
const MH_EXECUTE = 0x2;
const MH_DYLIB = 0x6;
const LC_VERSION_MIN_IPHONEOS = 0x25;
const LC_BUILD_VERSION = 0x32;
const LC_LOAD_DYLIB = 0x0c;
const LC_LOAD_WEAK_DYLIB = 0x80000018;
const LC_REEXPORT_DYLIB = 0x8000001f;

const EXPECTED_ICONS: Record<string, [number, number]> = {
  'Icon-76@2x.png': [152, 152],
  'Icon-76.png': [76, 76],
  'Icon-60@2x.png': [120, 120],
  'Icon-Small-40@2x.png': [80, 80],
  'Icon-Small-40.png': [40, 40],
  'Icon-On-76@2x.png': [152, 152],
  'Icon-On-76.png': [76, 76],
  'Icon-On-60@2x.png': [120, 120],
  'Icon-On-Small-40@2x.png': [80, 80],
  'Icon-On-Small-40.png': [40, 40]
};

type PlistValue = string | number | boolean | Buffer | Date | PlistValue[] | { [key: string]: PlistValue };

function decodeXmlEntities(text: string): string {
  return text
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'")
    .replace(/&#x([0-9a-fA-F]+);/g, (_m, hex: string) => String.fromCodePoint(Number.parseInt(hex, 16)))
    .replace(/&#([0-9]+);/g, (_m, dec: string) => String.fromCodePoint(Number.parseInt(dec, 10)))
    .replace(/&amp;/g, '&');
}

function parsePlistXml(xmlInput: string): PlistValue {
  const xml = xmlInput
    .replace(/<\?[\s\S]*?\?>/g, '')
    .replace(/<!DOCTYPE[\s\S]*?>/gi, '')
    .replace(/<!--[\s\S]*?-->/g, '');

  let pos = 0;

  function skipWs(): void {
    while (pos < xml.length && /\s/.test(xml[pos])) {
      pos++;
    }
  }

  function readTag(): { name: string; selfClosing: boolean; closing: boolean } {
    skipWs();
    assert.equal(xml[pos], '<', `Expected '<' at offset ${pos}`);
    const end = xml.indexOf('>', pos);
    assert.ok(end !== -1, `Unterminated XML tag at offset ${pos}`);
    const inside = xml.slice(pos + 1, end).trim();
    pos = end + 1;

    if (inside.startsWith('/')) {
      return { name: inside.slice(1).trim().split(/\s+/)[0], selfClosing: false, closing: true };
    }
    const selfClosing = inside.endsWith('/');
    const body = selfClosing ? inside.slice(0, -1).trim() : inside;
    const name = body.split(/\s+/)[0];
    return { name, selfClosing, closing: false };
  }

  function readTextUntilClose(tagName: string): string {
    const closeMarker = `</${tagName}>`;
    const end = xml.indexOf(closeMarker, pos);
    assert.ok(end !== -1, `Missing closing </${tagName}> tag`);
    const raw = xml.slice(pos, end);
    pos = end + closeMarker.length;
    return decodeXmlEntities(raw);
  }

  function parseValue(): PlistValue {
    const tag = readTag();
    assert.ok(!tag.closing, `Unexpected closing </${tag.name}>`);

    switch (tag.name) {
      case 'true':
        if (!tag.selfClosing) {
          readTextUntilClose('true');
        }
        return true;
      case 'false':
        if (!tag.selfClosing) {
          readTextUntilClose('false');
        }
        return false;
      case 'string':
        return tag.selfClosing ? '' : readTextUntilClose('string');
      case 'integer': {
        const text = tag.selfClosing ? '0' : readTextUntilClose('integer').trim();
        const val = Number.parseInt(text, 10);
        assert.ok(Number.isFinite(val), `Invalid plist integer: ${text}`);
        return val;
      }
      case 'real': {
        const text = tag.selfClosing ? '0' : readTextUntilClose('real').trim();
        const val = Number.parseFloat(text);
        assert.ok(Number.isFinite(val), `Invalid plist real: ${text}`);
        return val;
      }
      case 'data': {
        const b64 = tag.selfClosing ? '' : readTextUntilClose('data').replace(/\s+/g, '');
        return Buffer.from(b64, 'base64');
      }
      case 'date': {
        const text = tag.selfClosing ? '' : readTextUntilClose('date').trim();
        return new Date(text);
      }
      case 'array': {
        if (tag.selfClosing) {
          return [];
        }
        const items: PlistValue[] = [];
        while (true) {
          skipWs();
          if (xml.startsWith('</array>', pos)) {
            pos += '</array>'.length;
            return items;
          }
          items.push(parseValue());
        }
      }
      case 'dict': {
        if (tag.selfClosing) {
          return {};
        }
        const obj: { [key: string]: PlistValue } = {};
        while (true) {
          skipWs();
          if (xml.startsWith('</dict>', pos)) {
            pos += '</dict>'.length;
            return obj;
          }
          const keyTag = readTag();
          assert.ok(!keyTag.closing && keyTag.name === 'key', `Expected <key> inside <dict>, got <${keyTag.name}>`);
          const key = keyTag.selfClosing ? '' : readTextUntilClose('key');
          obj[key] = parseValue();
        }
      }
      default:
        throw new Error(`Unsupported plist XML element <${tag.name}>`);
    }
  }

  const rootTag = readTag();
  assert.ok(!rootTag.closing && rootTag.name === 'plist', `Expected <plist> root element, got <${rootTag.name}>`);
  if (rootTag.selfClosing) {
    return {};
  }
  const value = parseValue();
  const closeRoot = readTag();
  assert.ok(closeRoot.closing && closeRoot.name === 'plist', `Expected </plist>, got <${closeRoot.name}>`);
  return value;
}

function asDict(val: PlistValue, label: string): { [key: string]: PlistValue } {
  assert.ok(val !== null && typeof val === 'object' && !Array.isArray(val) && !Buffer.isBuffer(val) && !(val instanceof Date), `${label}: expected plist dict`);
  return val;
}

interface ZipEntry {
  name: string;
  compressionMethod: number;
  crc32: number;
  compressedSize: number;
  uncompressedSize: number;
  localHeaderOffset: number;
}

function parseZipCentralDirectory(zipBuf: Buffer): Map<string, ZipEntry> {
  assert.ok(zipBuf.length >= 22, 'ZIP file too small for EOCD');
  const minOffset = Math.max(0, zipBuf.length - 65557);
  let eocdOffset = -1;
  for (let i = zipBuf.length - 22; i >= minOffset; i--) {
    if (zipBuf.readUInt32LE(i) === 0x06054b50) {
      const commentLen = zipBuf.readUInt16LE(i + 20);
      if (i + 22 + commentLen === zipBuf.length) {
        eocdOffset = i;
        break;
      }
    }
  }
  assert.ok(eocdOffset !== -1, 'Invalid ZIP: EOCD signature (0x06054b50) not found');

  const diskNumber = zipBuf.readUInt16LE(eocdOffset + 4);
  const cdDisk = zipBuf.readUInt16LE(eocdOffset + 6);
  const entryCount = zipBuf.readUInt16LE(eocdOffset + 10);
  const cdSize = zipBuf.readUInt32LE(eocdOffset + 12);
  const cdOffset = zipBuf.readUInt32LE(eocdOffset + 16);

  assert.equal(diskNumber, 0, 'Multi-disk ZIP archives are not supported');
  assert.equal(cdDisk, 0, 'Multi-disk ZIP archives are not supported');
  assert.ok(cdOffset + cdSize <= eocdOffset, 'ZIP Central Directory bounds exceed archive');

  const entries = new Map<string, ZipEntry>();
  let cursor = cdOffset;
  for (let idx = 0; idx < entryCount; idx++) {
    assert.ok(cursor + 46 <= cdOffset + cdSize, `Truncated ZIP central directory header at index ${idx}`);
    const sig = zipBuf.readUInt32LE(cursor);
    assert.equal(sig, 0x02014b50, `Invalid Central Directory signature at offset ${cursor}`);

    const compressionMethod = zipBuf.readUInt16LE(cursor + 10);
    const crc32 = zipBuf.readUInt32LE(cursor + 16);
    const compressedSize = zipBuf.readUInt32LE(cursor + 20);
    const uncompressedSize = zipBuf.readUInt32LE(cursor + 24);
    const nameLen = zipBuf.readUInt16LE(cursor + 28);
    const extraLen = zipBuf.readUInt16LE(cursor + 30);
    const commentLen = zipBuf.readUInt16LE(cursor + 32);
    const localHeaderOffset = zipBuf.readUInt32LE(cursor + 42);

    const nameEnd = cursor + 46 + nameLen;
    assert.ok(nameEnd + extraLen + commentLen <= cdOffset + cdSize, `Truncated ZIP entry metadata at ${cursor}`);
    const name = zipBuf.subarray(cursor + 46, nameEnd).toString('utf8');
    entries.set(name, {
      name,
      compressionMethod,
      crc32,
      compressedSize,
      uncompressedSize,
      localHeaderOffset
    });
    cursor = nameEnd + extraLen + commentLen;
  }

  return entries;
}

function readZipEntryBuffer(zipBuf: Buffer, entries: Map<string, ZipEntry>, entryName: string): Buffer {
  const entry = entries.get(entryName);
  assert.ok(entry !== undefined, `Missing ZIP entry: ${entryName}`);

  const lh = entry.localHeaderOffset;
  assert.ok(lh + 30 <= zipBuf.length, `Truncated local file header for ${entryName}`);
  assert.equal(zipBuf.readUInt32LE(lh), 0x04034b50, `Invalid local file header signature for ${entryName}`);

  const lhNameLen = zipBuf.readUInt16LE(lh + 26);
  const lhExtraLen = zipBuf.readUInt16LE(lh + 28);
  const dataStart = lh + 30 + lhNameLen + lhExtraLen;
  const dataEnd = dataStart + entry.compressedSize;
  assert.ok(dataEnd <= zipBuf.length, `Truncated compressed data for ${entryName}`);

  const compressed = zipBuf.subarray(dataStart, dataEnd);
  let out: Buffer;
  if (entry.compressionMethod === 0) {
    out = Buffer.from(compressed);
  } else if (entry.compressionMethod === 8) {
    out = zlib.inflateRawSync(compressed);
  } else {
    throw new Error(`Unsupported ZIP compression method ${entry.compressionMethod} for ${entryName}`);
  }

  assert.equal(
    out.length,
    entry.uncompressedSize,
    `Uncompressed size mismatch for ${entryName}: expected ${entry.uncompressedSize}, got ${out.length}`
  );
  return out;
}

function parsePngDimensions(data: Buffer): [number, number] {
  const pngSig = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  assert.ok(data.length >= 24 && data.subarray(0, 8).equals(pngSig), 'Invalid PNG signature');
  const chunkLen = data.readUInt32BE(8);
  const chunkType = data.subarray(12, 16).toString('ascii');
  assert.ok(chunkType === 'IHDR' && chunkLen >= 13, 'Missing PNG IHDR chunk');
  const width = data.readUInt32BE(16);
  const height = data.readUInt32BE(20);
  return [width, height];
}

function findOtoolPath(): string | null {
  if (process.platform === 'win32') {
    return null;
  }
  const candidates = [
    process.env.OTOOL,
    process.env.THEOS ? path.join(process.env.THEOS, 'toolchain', 'linux', 'iphone', 'bin', 'otool') : null,
    path.join(os.homedir(), 'theos', 'toolchain', 'linux', 'iphone', 'bin', 'otool'),
    '/opt/theos/toolchain/linux/iphone/bin/otool'
  ].filter((x): x is string => Boolean(x));
  for (const cand of candidates) {
    if (fs.existsSync(cand)) {
      return cand;
    }
  }
  const probe = spawnSync('which', ['otool'], { encoding: 'utf8' });
  if (probe.status === 0 && probe.stdout.trim()) {
    return probe.stdout.trim();
  }
  return null;
}

function verifyArm64MachoBuffer(data: Buffer, expectedFiletypes: number[], label: string): { dylibs: string[] } {
  assert.ok(data.length >= 32, `Binary too small for ${label}`);

  const magic = data.readUInt32LE(0);
  const cputype = data.readUInt32LE(4);
  const filetype = data.readUInt32LE(12);
  const ncmds = data.readUInt32LE(16);

  assert.equal(magic, MH_MAGIC_64, `${label}: expected MH_MAGIC_64 (0xFEEDFACF), got 0x${magic.toString(16).toUpperCase()}`);
  assert.equal(cputype, CPU_TYPE_ARM64, `${label}: expected CPU_TYPE_ARM64 (0x0100000C), got 0x${cputype.toString(16).toUpperCase()}`);
  assert.ok(
    expectedFiletypes.includes(filetype),
    `${label}: unexpected Mach-O filetype 0x${filetype.toString(16).toUpperCase()}, expected one of ${expectedFiletypes.map((t) => `0x${t.toString(16)}`).join(', ')}`
  );

  let offset = 32;
  let minIosVersion: number | null = null;
  const dylibs: string[] = [];
  for (let i = 0; i < ncmds; i++) {
    if (offset + 8 > data.length) {
      break;
    }
    const cmd = data.readUInt32LE(offset);
    const cmdsize = data.readUInt32LE(offset + 4);
    assert.ok(cmdsize >= 8, `${label}: invalid Mach-O load command size ${cmdsize}`);
    if (cmd === LC_VERSION_MIN_IPHONEOS && cmdsize >= 16) {
      minIosVersion = data.readUInt32LE(offset + 8);
    } else if (cmd === LC_BUILD_VERSION && cmdsize >= 24) {
      minIosVersion = data.readUInt32LE(offset + 12);
    } else if ((cmd === LC_LOAD_DYLIB || cmd === LC_LOAD_WEAK_DYLIB || cmd === LC_REEXPORT_DYLIB) && cmdsize >= 24) {
      const nameOff = data.readUInt32LE(offset + 8);
      if (nameOff < cmdsize && offset + cmdsize <= data.length) {
        const raw = data.subarray(offset + nameOff, offset + cmdsize);
        const nul = raw.indexOf(0);
        const dylibPath = (nul === -1 ? raw : raw.subarray(0, nul)).toString('utf8');
        if (dylibPath) {
          dylibs.push(dylibPath);
        }
      }
    }
    offset += cmdsize;
  }

  assert.ok(minIosVersion !== null, `${label}: missing iOS min version load command`);
  const major = (minIosVersion >>> 16) & 0xffff;
  const minor = (minIosVersion >>> 8) & 0xff;
  assert.ok(major + "." + minor === m.minIosVersion, `${label}: expected deployment target iOS ${m.minIosVersion}, got ${major}.${minor}`);
  for (const dep of dylibs) {
    assert.ok(!/Carbon/i.test(dep), `${label}: forbidden Carbon dependency detected in Mach-O LC_LOAD_DYLIB: ${dep}`);
    assert.ok(!/WebKit/i.test(dep), `${label}: forbidden WebKit dependency detected in Mach-O LC_LOAD_DYLIB: ${dep}`);
  }
  console.log(`  [OK] ${label}: 64-bit Mach-O arm64 (filetype=0x${filetype.toString(16).toUpperCase()}, minOS=${major}.${minor}, dylibs=${dylibs.length})`);
  return { dylibs };
}

function verifyIpa(): void {
  console.log(`==> Verifying IPA: ${IPA_PATH}`);
  assert.ok(fs.existsSync(IPA_PATH) && fs.statSync(IPA_PATH).isFile(), `IPA not found at ${IPA_PATH}`);

  const zipBuf = fs.readFileSync(IPA_PATH);
  const entries = parseZipCentralDirectory(zipBuf);

  const hasAppPrefix = Array.from(entries.keys()).some((name) => name.startsWith(`Payload/${m.name}.app/`));
  assert.ok(hasAppPrefix, `Payload/${m.name}.app directory missing inside IPA`);

  for (const entryName of entries.keys()) {
    assert.ok(
      !/(\.otf$|\.ttf$|latinmodern-math|\/fonts\/|vendor\/)/i.test(entryName),
      `IPA mainBundle must not contain math fonts or vendor files: ${entryName}`
    );
  }

  const exeBuf = readZipEntryBuffer(zipBuf, entries, `Payload/${m.name}.app/${m.name}`);
  verifyArm64MachoBuffer(exeBuf, [MH_EXECUTE], `${m.name}.app/${m.name}`);

  assert.ok(!exeBuf.includes("UIApplicationMain"));
  const infoBuf = readZipEntryBuffer(zipBuf, entries, `Payload/${m.name}.app/Info.plist`);
  const info = asDict(parsePlistXml(infoBuf.toString('utf8')), `Payload/${m.name}.app/Info.plist`);
  assert.equal(info.CFBundleIdentifier, m.bundleId);
  assert.equal(info.CFBundleExecutable, m.name);
  assert.equal(info.CFBundleName, m.name);
  assert.equal(info.CFBundleDisplayName, m.displayName);
  assert.equal(info.CFBundleShortVersionString, m.version);
  assert.equal(info.CFBundleVersion, m.version);
  assert.equal(info.MinimumOSVersion, m.minIosVersion);
  assert.equal(info.UIApplicationExitsOnSuspend, true);

  for (const [iconName, expectedDim] of Object.entries(EXPECTED_ICONS)) {
    const iconBuf = readZipEntryBuffer(zipBuf, entries, `Payload/${m.name}.app/${iconName}`);
    const dims = parsePngDimensions(iconBuf);
    assert.deepEqual(dims, expectedDim, `${iconName}: expected ${expectedDim.join('x')}, got ${dims.join('x')}`);
  }

  console.log(`  [OK] IPA ZIP structure, Info.plist, zero leaked math fonts, and all ${Object.keys(EXPECTED_ICONS).length} icons verified.`);
}

function toWslPath(winPath: string, env: NodeJS.ProcessEnv): string {
  const resolved = path.win32.resolve(winPath);
  const driveMatch = /^([a-zA-Z]):\\(.*)$/.exec(resolved);
  if (driveMatch) {
    const drive = driveMatch[1].toLowerCase();
    const rest = driveMatch[2].replace(/\\/g, '/');
    return rest ? `/mnt/${drive}/${rest}` : `/mnt/${drive}`;
  }
  const probe = spawnSync('wsl.exe', ['--exec', 'wslpath', '-a', '-u', resolved], {
    encoding: 'utf8',
    env
  });
  if (probe.status === 0 && probe.stdout.trim()) {
    return probe.stdout.trim();
  }
  throw new Error(`Cannot translate Windows path to WSL path: ${resolved}`);
}

function runCommand(cmd: string, args: string[], env: NodeJS.ProcessEnv, input?: string): string {
  const res = spawnSync(cmd, args, {
    encoding: 'utf8',
    env,
    input,
    maxBuffer: 32 * 1024 * 1024
  });
  if (res.error) {
    throw res.error;
  }
  if (res.status !== 0) {
    throw new Error(`Command failed (${cmd} ${args.join(' ')}): ${res.stderr || res.stdout}`);
  }
  return res.stdout ?? '';
}

function parseTarListingModes(listing: string): Map<string, string> {
  const modes = new Map<string, string>();
  for (const rawLine of listing.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line) {
      continue;
    }
    // Format: -rwxr-xr-x root/root 12345 2026-12-25 10:00 ./path/to/file
    const parts = line.split(/\s+/);
    if (parts.length < 6) {
      continue;
    }
    const modeStr = parts[0];
    const entryPath = parts.slice(5).join(' ').replace(/^\.\//, './');
    modes.set(entryPath, modeStr);
  }
  return modes;
}

function assertArchiveMode(modes: Map<string, string>, entryPath: string, expectedMode: string): void {
  const normalized = entryPath.startsWith('./') ? entryPath : `./${entryPath}`;
  const actual = modes.get(normalized) ?? modes.get(normalized.slice(2));
  assert.ok(actual !== undefined, `Missing entry in DEB tar listing: ${normalized}`);
  assert.equal(actual, expectedMode, `${normalized}: expected mode ${expectedMode}, got ${actual}`);
}

function verifyDeb(): void {
  console.log(`==> Verifying DEB: ${DEB_PATH}`);
  assert.ok(fs.existsSync(DEB_PATH) && fs.statSync(DEB_PATH).isFile(), `DEB not found at ${DEB_PATH}`);

  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'verify_deb_'));
  try {
    const ctrlDir = path.join(tmpDir, 'DEBIAN');
    const dataDir = path.join(tmpDir, 'data');
    fs.mkdirSync(ctrlDir, { recursive: true });
    fs.mkdirSync(dataDir, { recursive: true });

    let ctrlListing = '';
    let dataListing = '';
    const isWin = process.platform === 'win32';
    const env: NodeJS.ProcessEnv = isWin ? { ...process.env, WSL_UTF8: '1' } : process.env;

    if (isWin) {
      const wslDeb = toWslPath(DEB_PATH, env);
      const wslCtrl = toWslPath(ctrlDir, env);
      const wslData = toWslPath(dataDir, env);
      const inspectScript = [
        'set -euo pipefail',
        'DEB_PATH="$1"',
        'CTRL_DIR="$2"',
        'DATA_DIR="$3"',
        'dpkg-deb -e "$DEB_PATH" "$CTRL_DIR"',
        'dpkg-deb -x "$DEB_PATH" "$DATA_DIR"',
        'echo "===CTRL_TAR==="',
        'dpkg-deb --ctrl-tarfile "$DEB_PATH" | tar -tv',
        'echo "===DATA_TAR==="',
        'dpkg-deb -c "$DEB_PATH"'
      ].join('\n') + '\n';
      const out = runCommand('wsl.exe', ['--exec', 'bash', '-s', '--', wslDeb, wslCtrl, wslData], env, inspectScript);
      const ctrlMarker = '===CTRL_TAR===';
      const dataMarker = '===DATA_TAR===';
      const ctrlIdx = out.indexOf(ctrlMarker);
      const dataIdx = out.indexOf(dataMarker);
      assert.ok(ctrlIdx !== -1 && dataIdx !== -1, 'Unexpected WSL dpkg-deb output format');
      ctrlListing = out.slice(ctrlIdx + ctrlMarker.length, dataIdx);
      dataListing = out.slice(dataIdx + dataMarker.length);
    } else {
      runCommand('dpkg-deb', ['-e', DEB_PATH, ctrlDir], env);
      runCommand('dpkg-deb', ['-x', DEB_PATH, dataDir], env);
      ctrlListing = runCommand('bash', ['-lc', 'dpkg-deb --ctrl-tarfile "$1" | tar -tv', '--', DEB_PATH], env);
      dataListing = runCommand('dpkg-deb', ['-c', DEB_PATH], env);
    }

    const ctrlModes = parseTarListingModes(ctrlListing);
    assertArchiveMode(ctrlModes, './control', '-rw-r--r--');
    assertArchiveMode(ctrlModes, './postinst', '-rwxr-xr-x');
    assertArchiveMode(ctrlModes, './prerm', '-rwxr-xr-x');

    const controlFile = path.join(ctrlDir, 'control');
    const postinstFile = path.join(ctrlDir, 'postinst');
    const prermFile = path.join(ctrlDir, 'prerm');
    assert.ok(fs.existsSync(controlFile), 'DEBIAN/control missing in DEB');
    assert.ok(fs.existsSync(postinstFile), 'DEBIAN/postinst missing in DEB');
    assert.ok(fs.existsSync(prermFile), 'DEBIAN/prerm missing in DEB');

    const ctrlText = fs.readFileSync(controlFile, 'utf8');
    for (const line of ['Name: ' + m.displayName, 'Version: ' + m.version, 'Description: ' + m.description])
      assert.ok(ctrlText.split(/\r?\n/).includes(line), 'Missing control field ' + line);
    assert.ok(ctrlText.includes(`Package: ${m.bundleId}`), `DEBIAN/control missing Package: ${m.bundleId}`);
    assert.ok(ctrlText.includes('Architecture: iphoneos-arm'), 'DEBIAN/control missing Architecture');
    assert.ok(ctrlText.includes('Depends: mobilesubstrate'), 'DEBIAN/control missing Depends');
    assert.ok(ctrlText.includes('Conflicts: com.local.imagentbridge'), 'DEBIAN/control missing Conflicts: com.local.imagentbridge');
    assert.ok(ctrlText.includes('Replaces: com.local.imagentbridge'), 'DEBIAN/control missing Replaces: com.local.imagentbridge');

    const postinstText = fs.readFileSync(postinstFile, 'utf8');
    assert.ok(postinstText.startsWith('#!/bin/sh'), 'DEBIAN/postinst must start with #!/bin/sh');
    assert.ok(postinstText.includes('export PATH="/usr/sbin:/usr/bin:/sbin:/bin:$PATH"'), 'DEBIAN/postinst missing explicit PATH');
    assert.ok(!postinstText.includes('/bin/launchctl'), 'DEBIAN/postinst must not hardcode /bin/launchctl');
    assert.ok(postinstText.includes('com.local.messagebulletindaemon.plist'), 'DEBIAN/postinst missing legacy LaunchDaemon cleanup');
    assert.ok(postinstText.includes('message_bulletin_daemon'), 'DEBIAN/postinst missing legacy daemon cleanup');
    assert.ok(postinstText.includes('ImagentTweak.dylib'), 'DEBIAN/postinst missing legacy ImagentTweak cleanup');
    assert.ok(postinstText.includes('ImagentMessage.dylib'), 'DEBIAN/postinst missing legacy ImagentMessage cleanup');
    assert.ok(postinstText.includes('MessageBulletin.bundle'), 'DEBIAN/postinst missing legacy MessageBulletin.bundle cleanup');
    assert.ok(postinstText.includes('/var/mobile/MessageBridge/.state'), 'DEBIAN/postinst missing legacy .state migration');
    assert.ok(!postinstText.includes('rm -rf /var/mobile/MessageBridge'), 'Keep legacy user data');
    assert.ok(postinstText.includes(`${m.runtimeDir}/state`), `DEBIAN/postinst missing ${m.runtimeDir}/state initialization`);
    assert.ok(postinstText.includes(`${m.runtimeDir}/fonts`), `DEBIAN/postinst missing ${m.runtimeDir}/fonts initialization`);
    assert.ok(postinstText.includes('latinmodern-math.otf') && postinstText.includes('latinmodern-math.plist'), 'DEBIAN/postinst missing math font permissions setup');
    assert.ok(
      postinstText.includes('deepseek.json') &&
        postinstText.includes('"llmUrl": "https://api.deepseek.com"') &&
        postinstText.includes('"llmApiKey": ""') &&
        postinstText.includes('"llmModel": "deepseek-flash"') &&
        !postinstText.includes('"api_url"'),
      'DEBIAN/postinst missing 3-field deepseek.json initialization'
    );
    assert.ok(postinstText.includes('chmod 0600') && postinstText.includes('deepseek.json'), 'DEBIAN/postinst must enforce 0600 on deepseek.json');
    assert.ok(
      postinstText.includes('test.md') &&
        postinstText.includes('# 一元二次方程与混合测试') &&
        postinstText.includes('总价为 $100。'),
      'DEBIAN/postinst missing verbatim test.md initialization'
    );
    assert.ok(postinstText.includes('chmod 0644') && postinstText.includes('test.md'), 'DEBIAN/postinst must enforce 0644 on test.md');
    assert.ok(!postinstText.includes("banner.json"));
    assert.ok(postinstText.includes('chown root:wheel'), 'DEBIAN/postinst missing chown root:wheel');
    assert.ok(postinstText.includes(`launchctl load -w /Library/LaunchDaemons/${m.daemonLabel}.plist`), 'DEBIAN/postinst missing LaunchDaemon load');
    assert.ok(postinstText.includes('killall -9 imagent'), 'DEBIAN/postinst missing imagent restart');
    assert.ok(postinstText.includes('killall -9 MobileSMS'), 'DEBIAN/postinst missing MobileSMS restart');
    assert.ok(postinstText.includes('killall -9 SpringBoard'), 'DEBIAN/postinst missing SpringBoard restart');

    const prermText = fs.readFileSync(prermFile, 'utf8');
    assert.ok(prermText.startsWith('#!/bin/sh'), 'DEBIAN/prerm must start with #!/bin/sh');
    assert.ok(prermText.includes('export PATH="/usr/sbin:/usr/bin:/sbin:/bin:$PATH"'), 'DEBIAN/prerm missing explicit PATH');
    assert.ok(!prermText.includes('/bin/launchctl'), 'DEBIAN/prerm must not hardcode /bin/launchctl');
    assert.ok(prermText.includes(`launchctl unload /Library/LaunchDaemons/${m.daemonLabel}.plist`), 'DEBIAN/prerm missing LaunchDaemon unload');

    const dataModes = parseTarListingModes(dataListing);
    assertArchiveMode(dataModes, `./Library/MobileSubstrate/DynamicLibraries/${m.tweakName}.dylib`, '-rwxr-xr-x');
    assertArchiveMode(dataModes, `./Library/MobileSubstrate/DynamicLibraries/${m.tweakName}.plist`, '-rw-r--r--');
    assert.doesNotMatch(dataListing, /AirImessage7IM\.|AirImessage7SpringBoard|BulletinBoardPlugins|banner\.json|vendor\/|\.(?:c|m|h|py)$/);
    assertArchiveMode(dataModes, `./usr/local/bin/${m.daemonName}`, '-rwxr-xr-x');
    assertArchiveMode(dataModes, `./Library/LaunchDaemons/${m.daemonLabel}.plist`, '-rw-r--r--');

    const relRuntime = m.runtimeDir.replace(/^\//, '');
    assertArchiveMode(dataModes, `./${relRuntime}/fonts/latinmodern-math.otf`, '-rw-r--r--');
    assertArchiveMode(dataModes, `./${relRuntime}/fonts/latinmodern-math.plist`, '-rw-r--r--');

    const msgDylib = path.join(dataDir, 'Library', 'MobileSubstrate', 'DynamicLibraries', `${m.tweakName}.dylib`);
    const msgPlist = path.join(dataDir, 'Library', 'MobileSubstrate', 'DynamicLibraries', `${m.tweakName}.plist`);
    const daemonBin = path.join(dataDir, 'usr', 'local', 'bin', m.daemonName);
    const ldPlist = path.join(dataDir, 'Library', 'LaunchDaemons', `${m.daemonLabel}.plist`);
    const fontOtf = path.join(dataDir, relRuntime, 'fonts', 'latinmodern-math.otf');
    const fontPlist = path.join(dataDir, relRuntime, 'fonts', 'latinmodern-math.plist');

    assert.ok(fs.existsSync(fontOtf) && fs.statSync(fontOtf).size > 10000, 'DEB math font latinmodern-math.otf missing or empty');
    const fontPlistDict = asDict(parsePlistXml(fs.readFileSync(fontPlist, 'utf8')), 'latinmodern-math.plist');
    assert.ok(Object.keys(fontPlistDict).length > 0, 'latinmodern-math.plist must be valid non-empty plist');

    const dylibMacho = verifyArm64MachoBuffer(fs.readFileSync(msgDylib), [MH_DYLIB], `${m.tweakName}.dylib`);
    assert.ok(
      dylibMacho.dylibs.some((d) => d.includes('CoreText.framework/CoreText')),
      `${m.tweakName}.dylib must link CoreText.framework`
    );
    verifyArm64MachoBuffer(fs.readFileSync(daemonBin), [MH_EXECUTE], `usr/local/bin/${m.daemonName}`);

    const otoolBin = findOtoolPath();
    if (otoolBin) {
      for (const targetBin of [msgDylib, daemonBin]) {
        const otoolOut = runCommand(otoolBin, ['-L', targetBin], env);
        assert.ok(!/Carbon/i.test(otoolOut), `otool -L found forbidden Carbon dependency in ${targetBin}:\n${otoolOut}`);
        assert.ok(!/WebKit/i.test(otoolOut), `otool -L found forbidden WebKit dependency in ${targetBin}:\n${otoolOut}`);
      }
      const dylibDeps = runCommand(otoolBin, ['-L', msgDylib], env);
      assert.ok(dylibDeps.includes('CoreText.framework/CoreText'), `otool -L missing CoreText.framework in ${msgDylib}`);
      console.log(`  [OK] otool -L verified zero Carbon and valid CoreText dependency.`);
    }

    const mp = asDict(parsePlistXml(fs.readFileSync(msgPlist, 'utf8')), `${m.tweakName}.plist`);
    const mpFilter = asDict(mp.Filter, `${m.tweakName}.plist Filter`);
    assert.equal(mpFilter.Mode, 'Any');
    assert.deepEqual(mpFilter.Executables, ['MobileSMS','SpringBoard','imagent']);
    assert.deepEqual(mpFilter.Bundles, ['com.apple.MobileSMS','com.apple.springboard']);
    const binary = fs.readFileSync(msgDylib);
    for (const symbol of [
      'CKTypingIndicatorLayer',
      'startPulseAnimation',
      'SBApplicationIcon',
      'Icon-On-76@2x.png',
      'AirRichTextRenderer',
      'AirMathAttachment',
      'AirMathDrawing',
      'MTMathListBuilder',
      'MTTypesetter',
      'air_md_parse',
      'air_math_layout_fit'
    ]) {
      assert.ok(binary.includes(symbol), `Missing expected symbol in ${m.tweakName}.dylib: ${symbol}`);
    }
    for (const forbidden of [
      'SBBannerController',
      'Carbon.framework',
      'MTMathUILabel',
      'WKWebView',
      'UIWebView',
      'CGBitmapContextCreate',
      'getValue:size:'
    ]) {
      assert.ok(!binary.includes(forbidden), `Forbidden symbol/API found in ${m.tweakName}.dylib: ${forbidden}`);
    }

    const lp = asDict(parsePlistXml(fs.readFileSync(ldPlist, 'utf8')), `${m.daemonLabel}.plist`);
    assert.equal(lp.Label, m.daemonLabel);
    assert.deepEqual(lp.ProgramArguments, [`/usr/local/bin/${m.daemonName}`]);
    assert.equal(lp.RunAtLoad, true);
    assert.equal(lp.KeepAlive, true);

    console.log('  [OK] DEB DEBIAN/{control,postinst,prerm}, fonts (0644), paths, permissions, plists, and both arm64 Mach-O binaries verified.');
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

function collectFilesRecursive(dir: string): string[] {
  const out: string[] = [];
  if (!fs.existsSync(dir)) return out;
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      out.push(...collectFilesRecursive(full));
    } else if (entry.isFile()) {
      out.push(full);
    }
  }
  return out;
}

function stripCommentsForScan(src: string): string {
  return src.replace(/\/\*[\s\S]*?\*\//g, '').replace(/\/\/.*$/gm, '');
}

function verifyStaticNoCarbonNoBitmap(): void {
  const richtextFiles = collectFilesRecursive(path.join(REPO_ROOT, 'src', 'richtext'));
  assert.ok(richtextFiles.length > 0, 'Missing src/richtext/ files');

  const msgHookPath = path.join(REPO_ROOT, 'src', 'imessage', 'MessageHook.m');
  assert.ok(fs.existsSync(msgHookPath), 'Missing src/imessage/MessageHook.m');

  const iosMathCodeFiles = [
    ...collectFilesRecursive(path.join(REPO_ROOT, 'vendor', 'iosMath', 'lib')),
    ...collectFilesRecursive(path.join(REPO_ROOT, 'vendor', 'iosMath', 'render'))
  ];
  assert.ok(iosMathCodeFiles.length > 0, 'Missing vendor/iosMath/{lib,render} files');

  const forbiddenGlobal = /\b(Carbon\.framework|UIGraphicsBeginImageContext|UIGraphicsBeginImageContextWithOptions|UIGraphicsGetImageFromCurrentImageContext|CGBitmapContextCreate|UIWebView|WKWebView|MTMathUILabel|NSHTMLTextDocumentType)\b|<Carbon\//;

  for (const file of [...richtextFiles, msgHookPath, ...iosMathCodeFiles]) {
    const raw = fs.readFileSync(file, 'utf8');
    const codeOnly = stripCommentsForScan(raw);
    const match = forbiddenGlobal.exec(codeOnly);
    assert.ok(match === null, `Forbidden Carbon/bitmap/WebView token "${match?.[0]}" in ${file}`);
    assert.ok(!codeOnly.includes('getValue:size:'), `Forbidden iOS 11+ getValue:size: API in ${file}`);
  }

  for (const file of [...richtextFiles, ...iosMathCodeFiles]) {
    const codeOnly = stripCommentsForScan(fs.readFileSync(file, 'utf8'));
    const withoutContainerSig = codeOnly.replace(/-\s*\(\s*(?:nullable\s+)?UIImage\s*\*\s*\)\s*imageForBounds\s*:/g, '');
    assert.ok(!/\bUIImage\b/.test(withoutContainerSig), `Forbidden UIImage usage in pure-vector math path: ${file}`);
  }

  const attachImpl = fs.readFileSync(path.join(REPO_ROOT, 'src', 'richtext', 'AirMathAttachment.m'), 'utf8');
  assert.match(attachImpl, /-\s*\(\s*UIImage\s*\*\s*\)\s*imageForBounds:[\s\S]*?return\s+nil\s*;/, 'AirMathAttachment imageForBounds: must return nil');

  console.log('  [OK] Static zero-Carbon and zero-bitmap-math checks passed for src/richtext/, MessageHook.m, and vendor/iosMath.');
}

function verifyFlatWorkspace(): void {
  const srcDir = path.join(REPO_ROOT, 'src');
  const nested: string[] = [];
  for (const entry of fs.readdirSync(srcDir, { withFileTypes: true })) {
    if (!entry.isDirectory()) {
      continue;
    }
    const subDir = path.join(srcDir, entry.name);
    const walk = (dir: string, relBase: string): void => {
      for (const child of fs.readdirSync(dir, { withFileTypes: true })) {
        if (child.isDirectory()) {
          const rel = path.join('src', relBase, child.name);
          nested.push(rel);
          walk(path.join(dir, child.name), path.join(relBase, child.name));
        }
      }
    };
    walk(subDir, entry.name);
  }
  assert.equal(nested.length, 0, `Workspace src/ polluted with nested directories: ${nested.join(', ')}`);
  console.log('  [OK] Workspace src/ remains strictly flat (zero mindepth-2 directories).');
}

function verifyDistInstaller(): void {
  const uninstall = path.join(DIST_DIR, "uninstall-ipa-deb.ts");
  assert.equal(fs.readFileSync(uninstall, "utf8"), fs.readFileSync(path.join(import.meta.dirname, "uninstall-ipa-deb.ts"), "utf8"));
  assert.match(execFileSync(process.execPath, [uninstall, "--help"], { encoding: "utf8" }), /both\|ipa\|deb/);
  assert.ok(fs.existsSync(DIST_DIR) && fs.statSync(DIST_DIR).isDirectory(), `Missing dist directory: ${DIST_DIR}`);
  const allowedSubdirs = new Set(['libimobiledevice.1.2.1-r1122-win-x64']);
  const unexpectedSubdirs = fs
    .readdirSync(DIST_DIR, { withFileTypes: true })
    .filter((d) => d.isDirectory() && !allowedSubdirs.has(d.name));
  assert.equal(
    unexpectedSubdirs.length,
    0,
    `dist/ must not contain unexpected subdirectories, found: ${unexpectedSubdirs.map((d) => d.name).join(', ')}`
  );

  assert.ok(fs.existsSync(INSTALL_SCRIPT_PATH) && fs.statSync(INSTALL_SCRIPT_PATH).isFile(), `Missing USB installer at ${INSTALL_SCRIPT_PATH}`);
  const installerText = fs.readFileSync(INSTALL_SCRIPT_PATH, 'utf8');
  assert.ok(installerText.includes(ipa), `install-ipa-deb.ts must reference ${m.name}.ipa`);
  assert.ok(installerText.includes(deb), `install-ipa-deb.ts must reference ${deb}`);
  assert.ok(installerText.includes(`const DEB_PACKAGE_ID = '${m.bundleId}'`), `install-ipa-deb.ts must verify ${m.bundleId}`);
  assert.ok(installerText.includes(`const DAEMON_LABEL = '${m.daemonLabel}'`), `install-ipa-deb.ts must check ${m.daemonLabel}`);
  assert.ok(installerText.includes("const LEGACY_IPA_BUNDLE_ID = 'com.local.imagentbridge'"), 'install-ipa-deb.ts must define LEGACY_IPA_BUNDLE_ID');
  assert.ok(installerText.includes("'-U', LEGACY_IPA_BUNDLE_ID"), `install-ipa-deb.ts must uninstall legacy IPA before installing ${m.name}.ipa`);
  const legacyAppMatches = installerText.match(/com\.local\.imagentbridge(?!daemon)/g) ?? [];
  assert.equal(legacyAppMatches.length, 1, 'install-ipa-deb.ts may only reference com.local.imagentbridge once for legacy IPA uninstall');
  assert.ok(!installerText.includes('com.local.messagebulletindaemon'), 'install-ipa-deb.ts must not reference legacy com.local.messagebulletindaemon');
  assert.ok(!installerText.includes('com.local.imagentbridgedaemon'), 'install-ipa-deb.ts must not contain typo com.local.imagentbridgedaemon');
  assert.ok(installerText.includes('export PATH="/usr/sbin:/usr/bin:/sbin:/bin:$PATH"'), 'install-ipa-deb.ts must set explicit PATH for launchctl/dpkg');
  assert.ok(installerText.includes('libimobiledevice.1.2.1-r1122-win-x64'), 'install-ipa-deb.ts must support libimobiledevice.1.2.1-r1122-win-x64 lookup');
  assert.ok(installerText.includes('HostKeyAlgorithms=+ssh-rsa'), 'install-ipa-deb.ts must pass HostKeyAlgorithms=+ssh-rsa for iOS 7 OpenSSH');
  assert.ok(installerText.includes("[IPROXY_PORT, '22', id]"), 'install-ipa-deb.ts must invoke iproxy with [port, 22, id] for libimobiledevice 1.2.1');
  assert.ok(
    installerText.includes("dpkg-query -W -f=\\'${Status}\\\\n\\' "),
    'install-ipa-deb.ts must verify dpkg-query status cleanly'
  );
  console.log('  [OK] dist/ flat layout and install-ipa-deb.ts verified.');
}

function main(): void {
  syncManifest(true);
  verifyStaticNoCarbonNoBitmap();
  verifyIpa();
  verifyDeb();
  verifyDistInstaller();
  verifyFlatWorkspace();
  console.log('[PASS] Track 2 IPA + DEB binary and layout verification succeeded.');
}

main();
