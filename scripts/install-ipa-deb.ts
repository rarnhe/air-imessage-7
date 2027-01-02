import { pathToFileURL } from 'node:url';
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import process from 'node:process';

const IPA_FILENAME = 'AirImessage7.ipa';
const DEB_FILENAME = 'com.local.airimessage7_1.0.0_iphoneos-arm.deb';
const LIBIMOBILEDEVICE_DIRNAME = 'libimobiledevice.1.2.1-r1122-win-x64';
const LEGACY_IPA_BUNDLE_ID = 'com.local.imagentbridge';
export const DEB_PACKAGE_ID = 'com.local.airimessage7';
const DAEMON_LABEL = 'com.airimessage7.daemon';
const IPROXY_PORT = '49227';

type InstallMode = 'both' | 'ipa' | 'deb';

function printHelp(): void {
  console.log(`Usage: node install-ipa-deb.ts [both|ipa|deb]

Install ${IPA_FILENAME} and/or ${DEB_FILENAME} onto a jailbroken iOS 7 device over USB
using libimobiledevice 1.2.1 (${LIBIMOBILEDEVICE_DIRNAME}) and OpenSSH.

Modes:
  both       Install both IPA and DEB (default)
  ipa        Install only ${IPA_FILENAME} via ideviceinstaller
  deb        Install only ${DEB_FILENAME} via iproxy (${IPROXY_PORT}->22) + ssh stdin stream
  -h, --help Show this help message`);
}

function parseMode(argv: string[]): InstallMode | null {
  if (argv.length === 0) {
    return 'both';
  }
  const arg = argv[0];
  if (arg === '--help' || arg === '-h') {
    printHelp();
    return null;
  }
  if (argv.length > 1 || (arg !== 'both' && arg !== 'ipa' && arg !== 'deb')) {
    throw new Error(`Invalid arguments: ${argv.join(' ')}. Expected [both|ipa|deb] or --help.`);
  }
  return arg;
}

function resolveArtifacts(mode: InstallMode): { scriptDir: string; artifactDir: string; ipaPath: string; debPath: string } {
  const scriptDir = import.meta.dirname;
  const fallbackDistDir = path.join(scriptDir, '..', 'dist');
  const needsIpa = mode === 'both' || mode === 'ipa';
  const needsDeb = mode === 'both' || mode === 'deb';

  for (const candidate of [scriptDir, fallbackDistDir]) {
    const ipaPath = path.join(candidate, IPA_FILENAME);
    const debPath = path.join(candidate, DEB_FILENAME);
    const hasIpa = !needsIpa || fs.existsSync(ipaPath);
    const hasDeb = !needsDeb || fs.existsSync(debPath);
    if (hasIpa && hasDeb) {
      return { scriptDir, artifactDir: candidate, ipaPath, debPath };
    }
  }

  throw new Error(
    `Missing required artifact(s) for mode "${mode}" in "${scriptDir}" or "${fallbackDistDir}". Run "npm run build:ios7" first.`
  );
}

function commandOnPath(exeName: string): boolean {
  const probe = process.platform === 'win32' ? 'where.exe' : 'which';
  const res = spawnSync(probe, [exeName], { stdio: 'ignore' });
  return res.status === 0;
}

export function resolveLibimobiledeviceTool(toolName: string, scriptDir: string, artifactDir: string): string {
  const exeName = process.platform === 'win32' ? `${toolName}.exe` : toolName;
  const candidates: string[] = [path.join(scriptDir, LIBIMOBILEDEVICE_DIRNAME)];

  if (path.resolve(artifactDir) !== path.resolve(scriptDir)) {
    candidates.push(path.join(artifactDir, LIBIMOBILEDEVICE_DIRNAME));
  }
  if (process.env.LOCALAPPDATA) {
    candidates.push(path.join(process.env.LOCALAPPDATA, 'Programs', LIBIMOBILEDEVICE_DIRNAME));
  }

  for (const dir of candidates) {
    const fullPath = path.join(dir, exeName);
    if (fs.existsSync(fullPath) && fs.statSync(fullPath).isFile()) {
      return fullPath;
    }
  }

  if (commandOnPath(exeName)) {
    return exeName;
  }

  throw new Error(
    `Cannot find "${exeName}". Searched:\n  - ${candidates.join('\n  - ')}\n  - system PATH`
  );
}

export function detectSingleDevice(ideviceIdBin: string): string {
  const output = execFileSync(ideviceIdBin, ['-l'], { encoding: 'utf8' });
  const ids = output
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter((line) => line.length > 0);

  if (ids.length === 0) {
    throw new Error('No iOS device detected via USB (idevice_id -l returned empty).');
  }
  if (ids.length > 1) {
    throw new Error(`Multiple iOS devices connected (${ids.join(', ')}). Disconnect extras and keep only one device.`);
  }
  return ids[0];
}

function installIpa(ideviceInstallerBin: string, id: string, ipaPath: string): void {
  console.log(`==> Removing legacy IPA (${LEGACY_IPA_BUNDLE_ID}) if installed on device ${id}...`);
  const uninstallRes = spawnSync(ideviceInstallerBin, ['-u', id, '-U', LEGACY_IPA_BUNDLE_ID], {
    encoding: 'utf8'
  });
  if (uninstallRes.error || uninstallRes.status !== 0) {
    console.log(`[info] Legacy IPA ${LEGACY_IPA_BUNDLE_ID} not present or skipped uninstall (continuing).`);
  } else {
    console.log(`[info] Removed legacy IPA ${LEGACY_IPA_BUNDLE_ID}.`);
  }

  console.log(`==> Installing IPA on device ${id}: ${ipaPath}`);
  const res = spawnSync(ideviceInstallerBin, ['-u', id, '-i', ipaPath], {
    encoding: 'utf8'
  });
  if (res.stdout) process.stdout.write(res.stdout);
  if (res.stderr) process.stderr.write(res.stderr);

  if (res.error) {
    throw new Error(`Failed to run ideviceinstaller: ${res.error.message}`);
  }
  if (res.status !== 0) {
    throw new Error(`ideviceinstaller failed with exit code ${res.status ?? 1}`);
  }
  const combined = `${res.stdout ?? ''}\n${res.stderr ?? ''}`;
  if (!/Install:\s*Complete/i.test(combined)) {
    throw new Error('ideviceinstaller did not report "Install: Complete".');
  }
}

function waitForPort(host: string, port: number, iproxyExitPromise: Promise<number | null>, timeoutMs = 5000): Promise<void> {
  return new Promise((resolve, reject) => {
    const deadline = Date.now() + timeoutMs;
    let settled = false;

    iproxyExitPromise.then(
      (code) => {
        if (!settled) {
          settled = true;
          reject(new Error(`iproxy exited early with code ${code ?? 'unknown'} before ${host}:${port} became ready.`));
        }
      },
      (err: unknown) => {
        if (!settled) {
          settled = true;
          reject(err instanceof Error ? err : new Error(String(err)));
        }
      }
    );

    const probe = (): void => {
      if (settled) return;
      const socket = net.createConnection({ host, port });
      socket.setTimeout(300);
      socket.once('connect', () => {
        socket.destroy();
        if (!settled) {
          settled = true;
          resolve();
        }
      });
      const retry = (): void => {
        socket.removeAllListeners();
        socket.destroy();
        if (settled) return;
        if (Date.now() >= deadline) {
          settled = true;
          reject(new Error(`Timed out waiting for iproxy on ${host}:${port}.`));
          return;
        }
        setTimeout(probe, 150);
      };
      socket.once('timeout', retry);
      socket.once('error', retry);
    };

    probe();
  });
}

async function installDeb(iproxyBin: string, id: string, debPath: string): Promise<void> {
  const remote =
    'export PATH="/usr/sbin:/usr/bin:/sbin:/bin:$PATH"; set -e; umask 077; pkg=$(mktemp /tmp/airimessage7.XXXXXX); trap \'rm -f "$pkg"\' EXIT; cat > "$pkg"; dpkg -i "$pkg"; dpkg-query -W -f=\'${Status}\\n\' ' +
    DEB_PACKAGE_ID +
    ' | grep -Fx "install ok installed"; launchctl list | grep -F ' +
    DAEMON_LABEL;

  console.log(`==> Streaming DEB over SSH and verifying ${DAEMON_LABEL}...`);
  await runDebCommand(iproxyBin, id, remote, debPath);
}

export async function runDebCommand(iproxyBin: string, id: string, remote: string, debPath?: string): Promise<void> {
  const sshBin = process.platform === 'win32' ? 'ssh.exe' : 'ssh';
  if (!commandOnPath(sshBin)) {
    throw new Error(`Required OpenSSH client "${sshBin}" was not found on PATH.`);
  }

  console.log(`==> Starting iproxy ${IPROXY_PORT} -> 22 for device ${id}...`);
  const iproxy = spawn(iproxyBin, [IPROXY_PORT, '22', id], { stdio: 'ignore' });
  const iproxyExitPromise = new Promise<number | null>((resolve, reject) => {
    iproxy.once('error', (err) => reject(new Error(`Failed to launch iproxy: ${err.message}`)));
    iproxy.once('exit', (code) => resolve(code));
  });

  try {
    await waitForPort('127.0.0.1', Number.parseInt(IPROXY_PORT, 10), iproxyExitPromise);

    const fd = debPath ? fs.openSync(debPath, 'r') : undefined;
    try {
      const sshRes = spawnSync(
        sshBin,
        [
          '-T',
          '-p',
          IPROXY_PORT,
          '-o',
          'HostKeyAlgorithms=+ssh-rsa',
          '-o',
          `HostKeyAlias=ipad-${id}`,
          '-o',
          'ConnectTimeout=10',
          'root@127.0.0.1',
          remote
        ],
        {
          stdio: [fd ?? 'ignore', 'inherit', 'inherit']
        }
      );
      if (sshRes.error) {
        throw new Error(`Failed to launch ${sshBin}: ${sshRes.error.message}`);
      }
      if (sshRes.status !== 0) {
        throw new Error(`SSH package command failed with exit code ${sshRes.status ?? 1}`);
      }
    } finally {
      if (fd !== undefined) fs.closeSync(fd);
    }
  } finally {
    if (!iproxy.killed) {
      iproxy.kill();
    }
  }
}

async function main(): Promise<void> {
  const mode = parseMode(process.argv.slice(2));
  if (mode === null) {
    return;
  }

  const { scriptDir, artifactDir, ipaPath, debPath } = resolveArtifacts(mode);
  const ideviceIdBin = resolveLibimobiledeviceTool('idevice_id', scriptDir, artifactDir);
  const id = detectSingleDevice(ideviceIdBin);
  console.log(`==> Detected iOS device: ${id}`);

  if (mode === 'both' || mode === 'ipa') {
    const ideviceInstallerBin = resolveLibimobiledeviceTool('ideviceinstaller', scriptDir, artifactDir);
    installIpa(ideviceInstallerBin, id, ipaPath);
  }

  if (mode === 'both' || mode === 'deb') {
    const iproxyBin = resolveLibimobiledeviceTool('iproxy', scriptDir, artifactDir);
    await installDeb(iproxyBin, id, debPath);
  }

  console.log('[PASS] Installation and launchd verification completed.');
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) main().catch((err: unknown) => {
  console.error(err instanceof Error ? err.message : err);
  process.exitCode = 1;
});
