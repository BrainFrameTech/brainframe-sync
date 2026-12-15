#!/usr/bin/env node
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Runs a command with the variables git sets for hooks removed.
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

const [command, ...args] = process.argv.slice(2);
const result = spawnSync(command, args, {
  stdio: 'inherit',
  env,
  // Windows needs a shell to launch dart.bat. Hook commands are fixed text.
  shell: process.platform === 'win32',
});
if (result.error) console.error(result.error.message);
process.exit(result.status ?? 1);
