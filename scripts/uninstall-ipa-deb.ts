import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { DEB_PACKAGE_ID, detectSingleDevice, resolveLibimobiledeviceTool, runDebCommand } from './install-ipa-deb.ts';

async function uninstall(args: string[]): Promise<void> {
  const mode = args[0] ?? 'both';
  if (mode === '--help' || mode === '-h') {
    console.log('Usage: node uninstall-ipa-deb.ts [both|ipa|deb] (default both). Keeps runtime data.');
    return;
  }
  if (args.length > 1 || !['both', 'ipa', 'deb'].includes(mode)) {
    throw new Error('Expected both, ipa or deb.');
  }
  const dir = import.meta.dirname;
  const tool = (name: string) => resolveLibimobiledeviceTool(name, dir, path.resolve(dir, '../dist'));
  const id = detectSingleDevice(tool('idevice_id'));
  const installer = mode === 'deb' ? null : tool('ideviceinstaller');
  if (mode !== 'ipa') {
    // The package prerm unloads launchd. Keep user settings for a later reinstall.
    const remote = [
      'export PATH="/usr/sbin:/usr/bin:/sbin:/bin:$PATH"',
      'set -e',
      'dpkg -r ' + DEB_PACKAGE_ID,
      'packages=$(dpkg-query -W -f=\'\${Package} \${Status}\\n\')',
      'if printf "%s\\n" "$packages" | grep -Fx "' + DEB_PACKAGE_ID + ' install ok installed"; then exit 1; fi'
    ].join('; ');
    await runDebCommand(tool('iproxy'), id, remote);
  }
  if (installer) {
    const result = spawnSync(installer, ['-u', id, '-U', DEB_PACKAGE_ID], { encoding: 'utf8' });
    if (result.error) throw result.error;
    const output = result.stdout + result.stderr;
    if (result.status !== 0 || !/Uninstall:\s*Complete/i.test(output)) {
      throw new Error('IPA removal was not confirmed: ' + output);
    }
  }
  console.log('Removed AirImessage7 (' + mode + '). Restart SpringBoard after removing the DEB.');
}

uninstall(process.argv.slice(2)).catch(error => {
  console.error(error.message);
  process.exitCode = 1;
});
