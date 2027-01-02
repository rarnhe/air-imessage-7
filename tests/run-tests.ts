import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO_ROOT = path.resolve(fileURLToPath(new URL('..', import.meta.url)));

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

function runNodeScript(scriptPath: string): number {
  const res = spawnSync(process.execPath, [scriptPath], {
    cwd: REPO_ROOT,
    stdio: 'inherit'
  });
  if (res.error) {
    throw res.error;
  }
  return res.status ?? 1;
}

function runOnUnix(conventionsOnly: boolean): number {
  if (conventionsOnly) {
    return runNodeScript(path.join(REPO_ROOT, 'tests', 'test_repo_conventions.ts'));
  }
  const res = spawnSync('make', ['-C', path.join(REPO_ROOT, 'tests'), 'test'], {
    cwd: REPO_ROOT,
    stdio: 'inherit',
    env: process.env
  });
  if (res.error) {
    throw res.error;
  }
  return res.status ?? 1;
}

function runOnWindows(conventionsOnly: boolean): number {
  console.log('==> [Windows Host] Running repo conventions & asset checks...');
  const convStatus = runNodeScript(path.join(REPO_ROOT, 'tests', 'test_repo_conventions.ts'));
  if (convStatus !== 0) {
    return convStatus;
  }

  if (conventionsOnly) {
    console.log('[PASS] Windows host convention checks completed (--conventions-only).');
    return 0;
  }

  const wslEnv: NodeJS.ProcessEnv = { ...process.env, WSL_UTF8: '1' };
  const cc = process.env.CC || 'gcc';
  const probe = spawnSync('wsl.exe', ['--exec', 'bash', '-s'], {
    input: `command -v make >/dev/null 2>&1 && command -v ${cc} >/dev/null 2>&1\n`,
    encoding: 'utf8',
    env: wslEnv
  });

  if (probe.error || probe.status !== 0) {
    console.error(
      `[ERROR] WSL2 Ubuntu with 'make' and '${cc}' is required to compile and run the C unit tests on Windows 11.`
    );
    console.error('        Install WSL2 Ubuntu (`wsl --install`) and inside WSL run: sudo apt-get update && sudo apt-get install -y build-essential');
    console.error('        Or pass `--conventions-only` to run only host TypeScript convention checks.');
    return 1;
  }

  const wslRoot = toWslPath(REPO_ROOT, wslEnv);
  const testScript = [
    'set -euo pipefail',
    `REPO_ROOT="${wslRoot}"`,
    `CC_BIN="${cc}"`,
    'NODE_BIN="$(command -v node || true)"',
    'if [ -z "${NODE_BIN}" ]; then',
    '  echo "WARNING: node not installed inside WSL; C tests will run via Makefile and conventions already passed on Windows host." >&2',
    '  TMP_TEST_DIR="/tmp/airimessage7_tests"',
    '  mkdir -p "${TMP_TEST_DIR}"',
    '  "${CC_BIN}" -std=c99 -Wall -Wextra -Werror -O2 -I"${REPO_ROOT}/src/imessage" "${REPO_ROOT}/src/imessage/message_core.c" "${REPO_ROOT}/tests/test_message_core.c" -o "${TMP_TEST_DIR}/test_message_core"',
    '  "${CC_BIN}" -std=c99 -Wall -Wextra -Werror -O2 -I"${REPO_ROOT}/src/richtext" -I"${REPO_ROOT}/vendor/md4c" "${REPO_ROOT}/vendor/md4c/md4c.c" "${REPO_ROOT}/vendor/md4c/entity.c" "${REPO_ROOT}/src/richtext/air_markdown_core.c" "${REPO_ROOT}/src/richtext/air_math_layout_core.c" "${REPO_ROOT}/tests/test_richtext_core.c" -lm -o "${TMP_TEST_DIR}/test_richtext_core"',
    '  "${CC_BIN}" -std=c99 -Wall -Wextra -Werror -O2 -I"${REPO_ROOT}/src/richtext" "${REPO_ROOT}/src/richtext/air_math_layout_core.c" "${REPO_ROOT}/tests/test_math_layout_core.c" -lm -o "${TMP_TEST_DIR}/test_math_layout_core"',
    '  "${TMP_TEST_DIR}/test_message_core"',
    '  "${TMP_TEST_DIR}/test_richtext_core"',
    '  "${TMP_TEST_DIR}/test_math_layout_core"',
    'else',
    '  make -C "${REPO_ROOT}/tests" test CC="${CC_BIN}"',
    'fi'
  ].join('\n') + '\n';

  console.log(`==> [WSL2] Compiling & running C unit tests (${cc})...`);
  const wslRun = spawnSync('wsl.exe', ['--exec', 'bash', '-s'], {
    input: testScript,
    encoding: 'utf8',
    stdio: ['pipe', 'inherit', 'inherit'],
    env: wslEnv
  });
  if (wslRun.error) {
    throw wslRun.error;
  }
  return wslRun.status ?? 1;
}

function main(): void {
  const args = process.argv.slice(2);
  const conventionsOnly = args.includes('--conventions-only');
  const code = process.platform === 'win32' ? runOnWindows(conventionsOnly) : runOnUnix(conventionsOnly);
  if (code !== 0) {
    process.exitCode = code;
  }
}

main();
