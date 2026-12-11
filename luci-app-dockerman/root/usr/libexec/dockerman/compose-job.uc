#!/usr/bin/env ucode

// Copyright 2026
// Docker Compose job runner for luci-app-dockerman
// Licensed to the public under the AGPL-3.0 license.
//
// This process is spawned detached by luci.dockerman_compose.start_job().
// It executes the argv arrays from plan.json sequentially, appends all
// output to the job log and records the exit status.

'use strict';

import * as fs from 'fs';

const jobdir = ARGV[0];

if (!jobdir) {
	exit(1);
}

const status_path = `${jobdir}/status`;
const exit_path = `${jobdir}/exit`;
const log_path = `${jobdir}/log`;
const plan_path = `${jobdir}/plan.json`;

function write_status(value) {
	try {
		fs.writefile(status_path, `${value}\n`);
	}
	catch (e) {
	}
}

function write_exit(value) {
	try {
		fs.writefile(exit_path, `${value}\n`);
	}
	catch (e) {
	}
}

let plan = null;

try {
	plan = json(fs.readfile(plan_path));
}
catch (e) {
	plan = null;
}

if (type(plan) != 'object' || type(plan.commands) != 'array' || !length(plan.commands)) {
	write_status('failed');
	write_exit(2);
	exit(2);
}

const max_bytes = int(plan.log_max_bytes ?? 4194304);
let log;
let written = 0;
let truncated = false;

try {
	let st = fs.stat(log_path);
	written = st ? st.size : 0;
	log = fs.open(log_path, 'a');
}
catch (e) {
	log = null;
}

if (!log) {
	write_status('failed');
	write_exit(3);
	exit(3);
}

function emit(text) {
	if (!text)
		return;

	if (written >= max_bytes) {
		if (!truncated) {
			try {
				log.write('\n[output truncated: log size limit reached]\n');
				log.flush();
			}
			catch (e) {
			}

			truncated = true;
		}

		return;
	}

	let allowed = max_bytes - written;
	let chunk = (length(text) > allowed) ? substr(text, 0, allowed) : text;

	try {
		log.write(chunk);
		log.flush();
	}
	catch (e) {
	}

	written += length(chunk);

	if (written >= max_bytes && !truncated) {
		truncated = true;
	}
}

function run_command(argv) {
	let cmd = [ '/bin/sh', '-c', 'HOME="${HOME:-/root}"; export HOME; exec "$@" 2>&1', 'sh' ];

	for (let arg in argv)
		push(cmd, arg);

	let proc;
	let rc = 127;

	try {
		// fs.popen() takes a string: single-quote every argument
		proc = fs.popen(join(' ', map(cmd, (a) => "'" + replace(`${a}`, "'", "'\\''") + "'")), 'r');
	}
	catch (e) {
		emit(`[failed to start command: ${e}]\n`);
		return 127;
	}

	if (!proc) {
		emit(`[failed to start command: ${fs.error()}]\n`);
		return 127;
	}

	let chunk;

	while (true) {
		try {
			chunk = proc.read(8192);
		}
		catch (e) {
			chunk = null;
		}

		if (chunk == null || chunk == '')
			break;

		emit(chunk);
	}

	try {
		rc = proc.close();
	}
	catch (e) {
		rc = 127;
	}

	return (rc == null) ? 127 : rc;
}

write_status('running');

let exit_code = 0;

for (let argv in plan.commands) {
	if (type(argv) != 'array' || !length(argv)) {
		exit_code = 2;
		break;
	}

	exit_code = run_command(argv);

	if (exit_code != 0)
		break;
}

write_exit(exit_code);
write_status((exit_code == 0) ? 'done' : 'failed');

try {
	log.close();
}
catch (e) {
}

exit(exit_code);
