#!/usr/bin/env node
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Runs a command with the variables git sets for hooks removed.
//
//   node tool/without_git_env.js [--cwd=DIR] COMMAND [ARGS...]
//
// Git points GIT_DIR and friends at this repo while a hook runs. When `dart`
// comes from a Flutter install, its launcher asks git for Flutter's own
// version and would read this repo instead, breaking the SDK.

'use strict';

const { spawnSync } = require('node:child_process');

const env = { ...process.env };
for (const name of ['GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE']) {
  delete env[name];
}

let argv = process.argv.slice(2);
let cwd;
if (argv[0] && argv[0].startsWith('--cwd=')) {
  cwd = argv[0].slice('--cwd='.length);
  argv = argv.slice(1);
}
const [command, ...args] = argv;
const result = spawnSync(command, args, {
  stdio: 'inherit',
  env,
  cwd,
  // Windows needs a shell to launch dart.bat. Hook commands are fixed text.
  shell: process.platform === 'win32',
});
if (result.error) console.error(result.error.message);
process.exit(result.status ?? 1);
