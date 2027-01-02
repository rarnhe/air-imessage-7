import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('..', import.meta.url));
const required = ['name', 'displayName', 'version', 'description', 'bundleId', 'daemonName',
  'daemonLabel', 'tweakName', 'notifyPrefix', 'runtimeDir', 'minIosVersion', 'sdkVersion',
  'archs', 'defaultTitle'] as const;
type Manifest = Record<typeof required[number], string>;
const read = (file: string) => fs.readFileSync(path.join(root, file), 'utf8').replace(/\r\n?/g, '\n');

export const manifest: Manifest = JSON.parse(read('app.manifest.json'));
const m = manifest;
for (const key of required) {
  const value = m[key];
  if (typeof value !== 'string' || !value.trim() || /[\r\n\0]/.test(value)) throw Error('Invalid manifest field: ' + key);
}
for (const value of [m.name, m.daemonName, m.tweakName])
  if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(value)) throw Error('Invalid Theos identifier: ' + value);
for (const value of [m.bundleId, m.daemonLabel, m.notifyPrefix])
  if (!/^[a-zA-Z0-9_-]+(?:\.[a-zA-Z0-9_-]+)+$/.test(value)) throw Error('Invalid identifier: ' + value);
for (const value of [m.version, m.sdkVersion, m.minIosVersion])
  if (!/^\d+\.\d+(?:\.\d+)?$/.test(value)) throw Error('Invalid version: ' + value);
if (m.archs !== 'arm64' || !/^\/var\/mobile\/Library\/[A-Za-z0-9_-]+$/.test(m.runtimeDir))
  throw Error('Unsupported architecture or runtime directory');

export const ipa = m.name + '.ipa';
export const deb = m.bundleId + '_' + m.version + '_iphoneos-arm.deb';

export function syncManifest(check = false): void {
  const emit = (file: string, content: string) => {
    const dest = path.join(root, file);
    if (fs.existsSync(dest) && read(file) === content) return;
    if (check) throw Error(file + ' differs from app.manifest.json. Run npm run sync:manifest');
    fs.writeFileSync(dest, content);
  };
  const vars = { APP_NAME:m.name, APP_VERSION:m.version, BUNDLE_ID:m.bundleId,
    DAEMON_NAME:m.daemonName, DAEMON_LABEL:m.daemonLabel, TWEAK_ID:m.tweakName,
    RUNTIME_DIR:m.runtimeDir, MIN_IOS:m.minIosVersion, SDK_VERSION:m.sdkVersion, APP_ARCHS:m.archs };
  const generated = 'Generated from app.manifest.json by scripts/manifest.ts';
  emit('src/manifest.mk', '# ' + generated + '\n' +
    Object.entries(vars).map(([k,v]) => k + '=' + v + '\n').join(''));
  const native = { APP_EXECUTABLE:m.name, APP_BUNDLE_ID:m.bundleId, APP_RUNTIME_DIR:m.runtimeDir,
    APP_NOTIFY_PREFIX:m.notifyPrefix, APP_DAEMON_NAME:m.daemonName, APP_DEFAULT_TITLE:m.defaultTitle };
  emit('src/Manifest.h', '// ' + generated + '\n#pragma once\n' +
    Object.entries(native).map(([k,v]) => '#define ' + k + ' ' + JSON.stringify(v) + '\n').join(''));
  let plist = read('Resources/Info.plist');
  for (const [key, value] of Object.entries({ CFBundleDisplayName:m.displayName,
    CFBundleName:m.name, CFBundleExecutable:m.name, CFBundleIdentifier:m.bundleId,
    CFBundleShortVersionString:m.version, CFBundleVersion:m.version, MinimumOSVersion:m.minIosVersion })) {
    const pattern = new RegExp('(<key>' + key + '</key>\\s*<string>)[^<]*(</string>)');
    if (!pattern.test(plist)) throw Error('Missing Info.plist key ' + key);
    const xml = value.replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('>','&gt;');
    plist = plist.replace(pattern, (_, start, end) => start + xml + end);
  }
  emit('Resources/Info.plist', plist);
  const locate = (dir: string, suffix: string, target: string) => {
    const files = fs.readdirSync(path.join(root, dir)).filter(s => s.endsWith(suffix));
    if (files.length !== 1) throw Error('Expected one ' + suffix + ' in ' + dir);
    const file = dir + '/' + files[0];
    if (file !== target) {
      if (check) throw Error('Run npm run sync:manifest to rename ' + file);
      fs.renameSync(path.join(root,file),path.join(root,target));
    }
  };
  locate('src/imessage', '.plist', 'src/imessage/' + m.tweakName + '.plist');
  const launch = 'src/' + m.daemonLabel + '.plist';
  locate('src', '.plist', launch);
  emit(launch, read(launch).replace(/(<key>Label<\/key>\s*<string>)[^<]*/, '$1' + m.daemonLabel)
    .replace(/\/usr\/local\/bin\/[^<]+/, '/usr/local/bin/' + m.daemonName));
  let control = read('src/control');
  for (const [key,value] of Object.entries({Package:m.bundleId, Name:m.displayName, Version:m.version,
    Description:m.description, Maintainer:m.name, Author:m.name}))
    control = control.replace(new RegExp('^' + key + ': .*$', 'm'), () => key + ': ' + value);
  emit('src/control', control);
  const pkg = JSON.parse(read('package.json'));
  Object.assign(pkg, {name:m.name.toLowerCase(), version:m.version, description:m.description});
  emit('package.json', JSON.stringify(pkg,null,2) + '\n');
  // The USB scripts also run from an extracted artifact without the repository.
  let installer = read('scripts/install-ipa-deb.ts');
  for (const [key,value] of Object.entries({IPA_FILENAME:ipa, DEB_FILENAME:deb,
    DEB_PACKAGE_ID:m.bundleId, DAEMON_LABEL:m.daemonLabel})) {
    const pattern = new RegExp("const " + key + " = '[^']*';");
    if (!pattern.test(installer)) throw Error('Missing USB constant ' + key);
    installer = installer.replace(pattern, "const " + key + " = '" + value + "';");
  }
  emit('scripts/install-ipa-deb.ts', installer);
}
