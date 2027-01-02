import {manifest, syncManifest} from '../scripts/manifest.ts';
import { createRequire } from "node:module";
createRequire(import.meta.url)("./test_config.mjs");
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO_ROOT = path.resolve(fileURLToPath(new URL('..', import.meta.url)));
const SRC_DIR = path.join(REPO_ROOT, 'src');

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

function readText(relPath: string): string {
  const full = path.join(REPO_ROOT, relPath);
  assert.ok(fs.existsSync(full) && fs.statSync(full).isFile(), `Missing required file: ${relPath}`);
  return fs.readFileSync(full, 'utf8');
}

function readPlist(relPath: string): { [key: string]: PlistValue } {
  return asDict(parsePlistXml(readText(relPath)), relPath);
}

function walkFiles(dir: string, skipDirNames: Set<string>): string[] {
  const results: string[] = [];
  if (!fs.existsSync(dir)) {
    return results;
  }
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    if (entry.isDirectory()) {
      if (skipDirNames.has(entry.name)) {
        continue;
      }
      results.push(...walkFiles(path.join(dir, entry.name), skipDirNames));
    } else if (entry.isFile()) {
      results.push(path.join(dir, entry.name));
    }
  }
  return results;
}

function assertFlatSrcHierarchy(): void {
  const nestedDirs: string[] = [];
  for (const entry of fs.readdirSync(SRC_DIR, { withFileTypes: true })) {
    if (!entry.isDirectory()) {
      continue;
    }
    const walkNested = (dir: string, relBase: string): void => {
      for (const child of fs.readdirSync(dir, { withFileTypes: true })) {
        if (child.isDirectory()) {
          const rel = path.join('src', relBase, child.name);
          nestedDirs.push(rel);
          walkNested(path.join(dir, child.name), path.join(relBase, child.name));
        }
      }
    };
    walkNested(path.join(SRC_DIR, entry.name), entry.name);
  }
  assert.equal(nestedDirs.length, 0, `Forbidden second-level directories found under src/: ${nestedDirs.join(', ')}`);
}

function assertNoLegacyRefInclusion(): void {
  const forbiddenToken = 'src' + '_ref';
  const checkDirs = [
    path.join(SRC_DIR, 'imessage'),
    path.join(SRC_DIR, 'daemon'),
    path.join(REPO_ROOT, 'tests'),
    path.join(REPO_ROOT, 'scripts'),
    path.join(REPO_ROOT, '.github')
  ];
  for (const dir of checkDirs) {
    for (const fpath of walkFiles(dir, new Set())) {
      const content = fs.readFileSync(fpath, 'utf8');
      assert.ok(!content.includes(forbiddenToken), `Forbidden reference to ${forbiddenToken} in ${fpath}`);
    }
  }
}

function assertZeroPythonTooling(): void {
  const refDirName = 'src' + '_ref';
  const pyExt = '.' + 'py';
  const pyWord = 'py' + 'thon';
  const skipDirs = new Set(['.git', 'node_modules', '.theos-cache', 'dist', 'packages', refDirName]);

  for (const fpath of walkFiles(REPO_ROOT, skipDirs)) {
    assert.ok(!fpath.toLowerCase().endsWith(pyExt), `Forbidden ${pyExt} file exists in repository: ${fpath}`);
  }

  const pyPattern = new RegExp(`\\b${pyWord}3?\\b|\\${pyExt}\\b`, 'i');
  const checkTargets = [
    path.join(REPO_ROOT, 'Makefile'),
    path.join(REPO_ROOT, 'package.json'),
    path.join(REPO_ROOT, 'tsconfig.json'),
    ...walkFiles(path.join(REPO_ROOT, 'scripts'), new Set()),
    ...walkFiles(path.join(REPO_ROOT, 'tests'), new Set()),
    ...walkFiles(path.join(REPO_ROOT, '.github'), new Set())
  ];

  for (const target of checkTargets) {
    if (!fs.existsSync(target) || !fs.statSync(target).isFile()) {
      continue;
    }
    const content = fs.readFileSync(target, 'utf8');
    const match = pyPattern.exec(content);
    assert.ok(match === null, `Forbidden ${pyWord} reference "${match?.[0]}" found in ${target}`);
  }
}

function assertPlistsValid(): void {
  syncManifest(true);
  const msgPlist = readPlist('src/imessage/' + manifest.tweakName + '.plist');
  const flt = asDict(msgPlist.Filter, 'Tweak plist Filter');
  assert.equal(flt.Mode, 'Any');
  assert.deepEqual(flt.Executables, ['MobileSMS','SpringBoard','imagent']);
  assert.deepEqual(flt.Bundles, ['com.apple.MobileSMS','com.apple.springboard']);


  const appPlist = readPlist('Resources/Info.plist');
  assert.equal(manifest.name, appPlist.CFBundleExecutable);
  assert.equal(manifest.displayName, appPlist.CFBundleDisplayName);
  assert.equal(manifest.bundleId, appPlist.CFBundleIdentifier);
  assert.equal(manifest.minIosVersion, appPlist.MinimumOSVersion);
  assert.ok(!fs.existsSync(path.join(SRC_DIR, "Resources")));
  assert.equal(appPlist.UIApplicationExitsOnSuspend, true);

  const daemonPlist = readPlist('src/' + manifest.daemonLabel + '.plist');
  assert.equal(manifest.daemonLabel, daemonPlist.Label);
  assert.deepEqual(daemonPlist.ProgramArguments, ["/usr/local/bin/" + manifest.daemonName]);
  assert.equal(daemonPlist.RunAtLoad, true);
  assert.equal(daemonPlist.KeepAlive, true);
}

function assertAppIconsValid(): void {
  const pngSig = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  const resDir = path.join(REPO_ROOT, 'Resources');

  for (const [iconName, expectedDim] of Object.entries(EXPECTED_ICONS)) {
    const iconPath = path.join(resDir, iconName);
    assert.ok(fs.existsSync(iconPath) && fs.statSync(iconPath).isFile(), `Missing icon: Resources/${iconName}`);
    const data = fs.readFileSync(iconPath);
    assert.ok(data.length >= 24 && data.subarray(0, 8).equals(pngSig), `Invalid PNG magic: Resources/${iconName}`);
    const chunkLen = data.readUInt32BE(8);
    const chunkType = data.subarray(12, 16).toString('ascii');
    assert.ok(chunkType === 'IHDR' && chunkLen >= 13, `Missing PNG IHDR chunk: Resources/${iconName}`);
    const width = data.readUInt32BE(16);
    const height = data.readUInt32BE(20);
    assert.deepEqual([width, height], expectedDim, `${iconName}: expected ${expectedDim.join('x')}, got ${width}x${height}`);
  }
}

function assertProtocolAlignment(): void {
  for (const expectedDir of ['imessage', 'daemon', 'richtext']) {
    const full = path.join(SRC_DIR, expectedDir);
    assert.ok(fs.existsSync(full) && fs.statSync(full).isDirectory(), `Missing expected src/${expectedDir}/ directory`);
  }

  const msgH = readText('src/imessage/message_core.h');
  for (const removed of ["bulletin","springboard"]) assert.ok(!fs.existsSync(path.join(SRC_DIR, removed)));
  for (const removedFile of ['src/imessage/richtext_core.h', 'src/imessage/richtext_core.c']) {
    assert.ok(!fs.existsSync(path.join(REPO_ROOT, removedFile)), `Legacy parser must be removed: ${removedFile}`);
  }
  const msgM = readText('src/imessage/MessageHook.m');
  const app = readText('src/main.m');
  const icon = readText('src/imessage/IconHook.m');
  const typing = readText('src/imessage/TypingIndicator.m');
  const daemon = readText('src/daemon/main.m');
  const textKitHooks = readText('src/richtext/AirTextKitHooks.m');
  const richRenderer = readText('src/richtext/AirRichTextRenderer.m');
  const mathAttach = readText('src/richtext/AirMathAttachment.m');

  assert.doesNotMatch(app + icon, /UIApplicationMain|AudioServicesPlaySystemSound|UIWindow|SBBanner/);
  assert.match(app, /notify_post\(APP_NOTIFY_PREFIX "\.toggle"/);
  assert.ok(icon.includes('APP_BUNDLE_ID') && icon.includes('reloadIconImagePurgingImageCache:'));
  assert.ok(icon.includes('Icon-On-76@2x.png') && icon.includes('iconTapped:'));
  for (const source of [icon,daemon,msgM]) assert.ok(source.includes('APP_NOTIFY_PREFIX ".state"'));
  assert.ok(daemon.includes('APP_NOTIFY_PREFIX ".toggle"'));
  assert.ok(msgH.includes('APP_BUNDLE_ID'));
  assert.doesNotMatch(typing + msgM, /SendUplinkAsync|setLocalUserIsTyping|_appendChatItem:/);
  for (const api of ['CKTypingIndicatorLayer','CKTranscriptTypingIndicatorCell','startPulseAnimation',
    '_handleTypingIndicationMessage:', 'setIncomingTypingMessage:', 'sendMessage:onService:newComposition:'])
    assert.ok(typing.includes(api), api);

  assert.ok(msgM.includes('FZMessage'));
  assert.ok(msgM.includes('didSendMessage:forChat:style:'));
  assert.ok(msgM.includes('didReceiveMessage:forChat:style:'));
  assert.ok(msgM.includes('sendMessage:toChat:style:account:'));
  assert.ok(msgM.includes('activeSessions') && msgM.includes('createSessionIfNecessary'));
  assert.ok(msgM.includes('CNFRegWizardController'));
  assert.ok(msgM.includes('IMAccount') && msgM.includes('IMDAccount'));
  assert.ok(msgM.includes('registrationAlertInfo'));
  assert.ok(msgM.includes('registrationError'));
  assert.ok(msgM.includes('setRegistrationStatus:error:alertInfo:'));
  assert.ok(msgM.includes('notifyDidSendMessageID:'));
  assert.ok(msgM.includes('didReceiveMessageDeliveryReceiptForMessageID:date:'));
  assert.ok(msgM.includes('isAccountActive:'));
  assert.ok(msgM.includes('processMessageForSending:toChat:style:completionBlock:'));

  assert.ok(msgM.includes('../richtext/AirRichTextRenderer.h'));
  assert.ok(msgM.includes('../richtext/AirTextKitHooks.h'));
  assert.ok(!msgM.includes('richtext' + '_core.h'));
  assert.ok(textKitHooks.includes('CKTextBalloonView'));
  assert.ok(textKitHooks.includes('CKBalloonTextView'));
  assert.ok(textKitHooks.includes('CKTextMessagePart'));
  assert.ok(textKitHooks.includes('air_richtext_adjust_top_alignment_inset'));
  assert.ok(textKitHooks.includes('AirClearBalloonLayoutManagerState'));
  assert.ok(!textKitHooks.includes('messageForBalloonView:'), 'AirTextKitHooks.m must never call unsafe messageForBalloonView:');
  assert.ok(textKitHooks.includes('clipsToBounds = NO'), 'AirTextKitHooks.m must disable clipsToBounds on rendered richtext balloon text views');
  assert.ok(!/\bcontentOffset\b/.test(textKitHooks), 'AirTextKitHooks.m must never mutate UIScrollView contentOffset');
  assert.ok(textKitHooks.includes('@try') && textKitHooks.includes('@catch') && textKitHooks.includes('AirRichTextLogException'));
  const stfBodyStart = textKitHooks.indexOf('hook_CKTextBalloonView_sizeThatFitsInsets(');
  const stfSingleStart = textKitHooks.indexOf('hook_CKBalloonTextView_sizeThatFitsInsetsSingle(');
  const setAttrBetween = textKitHooks.indexOf('hook_CKBalloonTextView_setAttributedText(');
  const stfEnd = textKitHooks.indexOf('AirRestoredPlainTextFromMessagePart(');
  assert.ok(stfBodyStart !== -1 && setAttrBetween > stfBodyStart && stfSingleStart > setAttrBetween && stfEnd > stfSingleStart);
  assert.ok(!textKitHooks.slice(stfBodyStart, setAttrBetween).includes('AirConfigureTextViewForRichText'), 'CKTextBalloonView sizeThatFits must not call AirConfigureTextViewForRichText');
  assert.ok(!textKitHooks.slice(stfSingleStart, stfEnd).includes('AirConfigureTextViewForRichText'), 'CKBalloonTextView sizeThatFits must not call AirConfigureTextViewForRichText');
  assert.ok(textKitHooks.includes('gLastKnownScreenBucketWidth') && textKitHooks.includes('air_richtext_quantize_width'));
  assert.ok(textKitHooks.includes('gInSizeThatFits'), 'AirTextKitHooks.m must guard sizeThatFits against reentrancy');
  assert.ok(richRenderer.includes('AirRichTextIsProtectedConfigAccount'));
  assert.ok(richRenderer.includes('static BOOL gAirRichTextDiagEnabled = NO;'), 'AirRichTextRenderer.m must default diag logging to NO');
  assert.ok(richRenderer.includes('air_richtext_html_to_markdown_alloc'), 'AirRichTextRenderer.m must use pure-native HTML-to-Markdown');
  assert.ok(richRenderer.includes('[RichText:EXC]'), 'AirRichTextRenderer.m must log exceptions with [RichText:EXC]');
  const richTypes = readText('src/richtext/AirRichTextTypes.h');
  assert.ok(richTypes.includes('#define AIR_RICHTEXT_RENDER_VERSION 5u'), 'AIR_RICHTEXT_RENDER_VERSION must be 5u');
  const rootMk = readText('src/Makefile');
  const imMk = readText('src/imessage/Makefile');
  const daemonMk = readText('src/daemon/Makefile');
  assert.ok(rootMk.includes('-fobjc-exceptions') && !rootMk.includes('-fno-objc-exceptions'));
  assert.ok(imMk.includes('-fobjc-exceptions') && !imMk.includes('-fno-objc-exceptions'));
  assert.ok(daemonMk.includes('ImageIO') && daemonMk.includes('CoreGraphics') && daemonMk.includes('MobileCoreServices'));
  assert.ok(!daemonMk.includes('UIKit') && !daemonMk.includes('Carbon'));
  assert.ok(daemon.includes('CGImageSourceCreateWithURL') && daemon.includes('CGImageDestinationCreateWithData'));
  assert.ok(daemon.includes('data:image/jpeg;base64,'));
  assert.ok(daemon.includes('@"/var/mobile/"') && daemon.includes('未收到有效文字或图片内容。'));
  assert.ok(msgM.includes('ExtractMessageImagePaths') && msgM.includes('imagePaths') && msgM.includes('imb_should_intercept_outgoing_with_attachments'));
  assert.ok(msgM.includes('ExpandMobilePath') && msgM.includes('FileHasImageMagicBytes') && msgM.includes('Transfer extract:'));
  assert.ok(msgM.includes('未能读取到图片附件文件'));
  const mathDrawing = readText('src/richtext/AirMathDrawing.m');
  assert.ok(mathDrawing.includes('air_math_drawing_should_allow_layout_manager'));
  assert.ok(mathDrawing.includes('air_math_drawing_should_render_glyph'));
  assert.ok(mathDrawing.includes('air_math_compute_clamped_baseline_y'));
  assert.ok(mathDrawing.includes('air_math_compute_inline_aligned_baseline_y'));
  assert.ok(mathDrawing.includes('air_code_card_compute_vertical_bounds'));
  assert.ok(mathDrawing.includes('AirDrawCodeBlockCardsInGlyphRange'));
  assert.ok(mathDrawing.includes('0.065') && mathDrawing.includes('0.18'));
  assert.ok(!mathDrawing.includes('minY - 14.0'), 'AirMathDrawing.m must not encroach upward by 14pt into previous line');
  assert.ok(mathDrawing.includes('@try') && mathDrawing.includes('@catch') && mathDrawing.includes('AirRichTextLogException'));
  assert.ok(mathDrawing.includes('CGContextAddArcToPoint') && mathDrawing.includes('CTLineDraw'));
  assert.ok(mathDrawing.includes('lineFragmentUsedRectForGlyphAtIndex:'));
  assert.ok(mathDrawing.includes('[NSThread isMainThread]'));
  assert.ok(mathDrawing.includes('rangeOfString:@"\\uFFFC"'));
  assert.ok(mathDrawing.includes('AirMathDrawingClearLayoutManagerState'));
  const mdParser = readText('src/richtext/AirMarkdownParser.m');
  assert.ok(mdParser.includes('kAirRichTextCodeBlockAttributeName') && mdParser.includes('"isLightText": @(isLightText)'));
  assert.ok(mdParser.includes('spacerStyle.minimumLineHeight = 10.0') && mdParser.includes('spacerStyle.maximumLineHeight = 10.0'));
  assert.ok(mdParser.includes('cStyle.paragraphSpacingBefore = 0.0') && mdParser.includes('cStyle.paragraphSpacing = 0.0'));
  assert.ok(mdParser.includes('\\u200B'));
  assert.ok(mdParser.includes('ceil(hFont.lineHeight + 1.0)'));
  assert.ok(mdParser.includes('bodyMinLineHeight = ceil(baseFont.lineHeight + 2.0)'));
  assert.ok(mdParser.includes('bodyLineSpacing = 3.0'));
  assert.ok(!mdParser.includes('[[NSAttributedString alloc] initWithString:@"\\n"]'), 'AirMarkdownParser.m must not append unattributed newline');
  const richCache = readText('src/richtext/AirRichTextCache.m');
  assert.ok(richCache.includes('_hotRenderedDict') && richCache.includes('_hotMathDict'));
  assert.ok(richCache.includes('AIR_DISK_AST_MAX_FILES') && richCache.includes('AIR_DISK_AST_MAX_BYTES'));
  assert.ok(richCache.includes('air_richtext_is_protected_account') && richCache.includes('air_should_bypass_richtext_for_conversation'));
  assert.ok(richCache.includes('air_richtext_quantize_width'));
  const mtListDisplay = readText('vendor/iosMath/render/MTMathListDisplay.m');
  assert.match(mtListDisplay, /-\s*\(\s*void\s*\)\s*dealloc[\s\S]*?if\s*\(\s*_line\s*\)\s*\{\s*CFRelease\(_line\);\s*_line\s*=\s*NULL;/);
  assert.ok(typing.includes('ReleaseMessage(NO)') && typing.includes('controller.view.window'));
  assert.ok(typing.includes('CATransaction') && typing.includes('setDisableActions:YES') && typing.includes('indicator.opacity = 0.0f'));
  assert.match(mathAttach, /-\s*\(\s*UIImage\s*\*\s*\)\s*imageForBounds:[\s\S]*?return\s+nil\s*;/);

  const requiredRichTextFiles = [
    'src/richtext/AirRichTextTypes.h',
    'src/richtext/air_markdown_core.h',
    'src/richtext/air_markdown_core.c',
    'src/richtext/air_math_layout_core.h',
    'src/richtext/air_math_layout_core.c',
    'src/richtext/AirMarkdownParser.h',
    'src/richtext/AirMarkdownParser.m',
    'src/richtext/AirMathRenderer.h',
    'src/richtext/AirMathRenderer.m',
    'src/richtext/AirMathAttachment.h',
    'src/richtext/AirMathAttachment.m',
    'src/richtext/AirMathDrawing.h',
    'src/richtext/AirMathDrawing.m',
    'src/richtext/AirRichTextCache.h',
    'src/richtext/AirRichTextCache.m',
    'src/richtext/AirTextKitHooks.h',
    'src/richtext/AirTextKitHooks.m',
    'src/richtext/AirRichTextRenderer.h',
    'src/richtext/AirRichTextRenderer.m'
  ];
  for (const rel of requiredRichTextFiles) {
    assert.ok(fs.existsSync(path.join(REPO_ROOT, rel)), `Missing required richtext module: ${rel}`);
  }

  const requiredVendorFiles = [
    'vendor/md4c/SOURCE.md',
    'vendor/md4c/LICENSE',
    'vendor/md4c/md4c.h',
    'vendor/md4c/md4c.c',
    'vendor/md4c/entity.h',
    'vendor/md4c/entity.c',
    'vendor/iosMath/SOURCE.md',
    'vendor/iosMath/LICENSE',
    'vendor/iosMath/fonts/latinmodern-math.otf',
    'vendor/iosMath/fonts/latinmodern-math.plist',
    'vendor/iosMath/lib/MTMathListBuilder.m',
    'vendor/iosMath/render/internal/MTTypesetter.m'
  ];
  for (const rel of requiredVendorFiles) {
    assert.ok(fs.existsSync(path.join(REPO_ROOT, rel)), `Missing required vendor file: ${rel}`);
  }
  for (const forbiddenVendorDir of ['vendor/iosMath/iosMathTests', 'vendor/iosMath/MathExamples', 'vendor/md4c/test']) {
    assert.ok(!fs.existsSync(path.join(REPO_ROOT, forbiddenVendorDir)), `Forbidden demo/test dir in vendor/: ${forbiddenVendorDir}`);
  }

  assert.ok(msgM.includes('signed char *error'), 'CKConversation canSendWithError: must use signed char *error, never id *');
  assert.ok(!msgM.includes(', id *err'), 'MessageHook.m must not use bare id * under ARC for NSError** out params');

  const stripComments = (src: string) => src.replace(/\/\*[\s\S]*?\*\//g, '').replace(/\/\/.*$/gm, '');
  const forbiddenMathRender = /\b(Carbon\.framework|UIGraphicsBeginImageContext|UIGraphicsBeginImageContextWithOptions|UIGraphicsGetImageFromCurrentImageContext|CGBitmapContextCreate|UIWebView|WKWebView|MTMathUILabel|NSHTMLTextDocumentType)\b|<Carbon\//;
  const oldParserPat = new RegExp('richtext' + '_core\\.[ch]');

  for (const srcFile of walkFiles(SRC_DIR, new Set())) {
    const srcContent = fs.readFileSync(srcFile, 'utf8');
    assert.ok(!srcContent.includes('object_setIvar'), `Forbidden unsafe object_setIvar in ${srcFile}`);
    assert.ok(!srcContent.includes('banner' + '.plist'), `Deprecated banner.plist reference must not appear in ${srcFile}`);
    assert.ok(!srcContent.includes(', id *err'), `Forbidden bare id * under ARC in ${srcFile}`);
    assert.ok(!oldParserPat.test(srcContent), `Legacy parser reference must not appear in ${srcFile}`);
    if (srcFile.includes(`${path.sep}richtext${path.sep}`) || srcFile.endsWith(`${path.sep}MessageHook.m`)) {
      const codeOnly = stripComments(srcContent);
      const m = forbiddenMathRender.exec(codeOnly);
      assert.ok(m === null, `Forbidden Carbon/bitmap/WebView token "${m?.[0]}" in ${srcFile}`);
      if (srcFile.includes(`${path.sep}richtext${path.sep}`)) {
        const noSig = codeOnly.replace(/-\s*\(\s*(?:nullable\s+)?UIImage\s*\*\s*\)\s*imageForBounds\s*:/g, '');
        assert.ok(!/\bUIImage\b/.test(noSig), `Forbidden UIImage usage in pure-vector ${srcFile}`);
      }
    }
  }

  /* Ensure deprecated virtual handles and old brand names are completely removed */
  const bannedHandles = ['-' + 'banner', 'bot' + '@local'];
  const oldBrandA = 'IM' + 'Bridge';
  const oldBrandB = 'IM ' + 'Bridge';
  const scanDirs = [
    SRC_DIR,
    path.join(REPO_ROOT, 'tests'),
    path.join(REPO_ROOT, 'scripts'),
    path.join(REPO_ROOT, '.github')
  ];
  for (const dir of scanDirs) {
    for (const fpath of walkFiles(dir, new Set())) {
      const raw = fs.readFileSync(fpath, 'utf8');
      const lower = raw.toLowerCase();
      for (const banned of bannedHandles) {
        assert.ok(!lower.includes(banned), `Deprecated handle "${banned}" must not appear in ${fpath}`);
      }
      assert.ok(!raw.includes(oldBrandA) && !raw.includes(oldBrandB), `Legacy brand name must not appear in ${fpath}`);
    }
  }
}

function main(): void {
  assertFlatSrcHierarchy();
  assertNoLegacyRefInclusion();
  assertZeroPythonTooling();
  assertPlistsValid();
  assertAppIconsValid();
  assertProtocolAlignment();
  console.log('[PASS] test_repo_conventions: all hierarchy, zero-script, icon, plist, and protocol checks passed.');
}

main();
