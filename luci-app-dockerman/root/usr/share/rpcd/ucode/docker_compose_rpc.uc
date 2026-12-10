#!/usr/bin/env ucode

// Copyright 2026 luci-app-dockerman contributors
// Licensed to the public under the Apache License 2.0.
//
// Docker Compose management for luci-app-dockerman.
//
// The Docker Engine API has no compose endpoint, so every operation is
// delegated to the local compose CLI. Projects live in a single base
// directory (one sub directory per project), which keeps every file
// operation inside a well defined area.
//
// Long running commands (up/down/pull/build/...) are detached into a job
// which writes to a log file, so the RPC call returns immediately and the
// web UI can poll for progress instead of hitting a ubus timeout.

'use strict';

import * as fs from 'fs';
import { cursor } from 'uci';

const caller = trim(fs.readfile('/proc/self/comm'));

const DEFAULT_DIR = '/etc/docker/compose';
const JOB_DIR = '/tmp/dockerman-compose';
const JOB_MAX_AGE = 3600;        // prune finished jobs after an hour
const LOG_LIMIT = 128 * 1024;    // max log bytes returned per poll
const FILE_LIMIT = 512 * 1024;   // max size of an editable compose file

const COMPOSE_FILES = [ 'compose.yaml', 'compose.yml', 'docker-compose.yaml', 'docker-compose.yml' ];
const DEFAULT_COMPOSE_FILE = 'compose.yaml';

// Commands the web UI may run. Interactive commands (exec, attach, run) and
// anything able to reach outside of the project directory are left out.
const ALLOWED_COMMANDS = {
	up: true, down: true, start: true, stop: true, restart: true,
	pull: true, push: true, build: true, kill: true, pause: true,
	unpause: true, rm: true, wait: true, create: true,
	logs: true, ps: true, config: true, top: true, images: true,
};

// Commands which may run for a long time and are therefore always detached
const ASYNC_COMMANDS = {
	up: true, down: true, start: true, stop: true, restart: true,
	pull: true, push: true, build: true, kill: true, pause: true,
	unpause: true, rm: true, wait: true, create: true,
};

// Commands which benefit from plain (non TTY) progress output
const PROGRESS_COMMANDS = { up: true, pull: true, push: true, build: true, create: true };

// Options which would allow a caller to leave the project directory
const BLOCKED_FLAGS = {
	'-f': true, '--file': true,
	'-p': true, '--project-name': true,
	'--project-directory': true,
	'--env-file': true,
	'-o': true, '--output': true,
};

const EXIT_MARKER = '__DM_RC__';


function shq(str) {
	return "'" + join("'\\''", split(`${str}`, "'")) + "'";
}

function is_dir(path) {
	return fs.lsdir(path) != null;
}

function is_file(path) {
	return fs.access(path, 'f') && !is_dir(path);
}

function ensure_dir(path) {
	if (!path || path == '/')
		return true;

	if (is_dir(path))
		return true;

	let parent = fs.dirname(path);
	if (parent && parent != path)
		ensure_dir(parent);

	return fs.mkdir(path) != null;
}

function rm_rf(path) {
	// never follow symlinks out of the project directory
	if (fs.readlink(path) != null)
		return fs.unlink(path) != null;

	if (is_dir(path)) {
		for (let name in (fs.lsdir(path) ?? []))
			rm_rf(path + '/' + name);

		return fs.rmdir(path) != null;
	}

	if (fs.access(path, 'f'))
		return fs.unlink(path) != null;

	return false;
}

function base_dir() {
	let dir = null;
	let ctx = cursor();

	if (ctx) {
		dir = ctx.get('dockerman', 'compose', 'dir');
		ctx.unload();
	}

	if (!dir || type(dir) != 'string')
		dir = DEFAULT_DIR;

	while (length(dir) > 1 && substr(dir, -1) == '/')
		dir = substr(dir, 0, length(dir) - 1);

	return dir ? dir : '/';
}

function docker_host() {
	let ctx = cursor();
	if (!ctx)
		return '';

	let hosts = ctx.get('dockerd', 'globals', 'hosts');
	ctx.unload();

	let list = [];
	if (type(hosts) == 'array')
		list = hosts;
	else if (hosts)
		list = [ hosts ];

	for (let host in list) {
		if (!host || type(host) != 'string')
			continue;

		if (index(host, '://') != -1)
			return host;

		if (index(host, '/') != -1)
			return 'unix://' + host;
	}

	return '';
}

function valid_name(name) {
	return type(name) == 'string' && match(name, /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/) != null;
}

function valid_file(name) {
	return type(name) == 'string' && match(name, /^\.?[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/) != null;
}

function valid_job(job) {
	return type(job) == 'string' && match(job, /^job\.[A-Za-z0-9_-]{1,32}$/) != null;
}

function valid_arg(arg) {
	if (type(arg) != 'string' || length(arg) == 0 || length(arg) > 256)
		return false;

	if (index(arg, '..') != -1)
		return false;

	if (match(arg, /^-{1,2}[A-Za-z][A-Za-z0-9-]*(=[A-Za-z0-9._:@,+\/=-]*)?$/) != null)
		return true;

	return match(arg, /^[A-Za-z0-9][A-Za-z0-9._:@,+\/=-]*$/) != null;
}

function valid_args(args) {
	if (args == null)
		return true;

	if (type(args) != 'array')
		return false;

	for (let arg in args) {
		if (!valid_arg(arg))
			return false;

		let flag = split(arg, '=', 2)[0];
		if (BLOCKED_FLAGS[flag])
			return false;
	}

	return true;
}

// Project directory, guaranteed to be a real directory below the base dir
function project_dir(name) {
	if (!valid_name(name))
		return null;

	let base = base_dir();
	let path = base + '/' + name;

	if (!is_dir(path))
		return null;

	let real = fs.realpath(path);
	let real_base = fs.realpath(base);

	if (!real || !real_base || index(real, real_base + '/') != 0)
		return null;

	return path;
}

function project_file(name, file) {
	let dir = project_dir(name);

	if (!dir || !valid_file(file))
		return null;

	let path = dir + '/' + file;

	if (fs.access(path, 'f')) {
		let real = fs.realpath(path);
		let real_dir = fs.realpath(dir);

		if (!real || !real_dir || index(real, real_dir + '/') != 0)
			return null;
	}

	return path;
}

let compose_bin_cache;

function compose_bin() {
	if (compose_bin_cache != null)
		return compose_bin_cache;

	let candidates = [];

	if (fs.access('/usr/bin/docker', 'x'))
		push(candidates, 'docker compose');

	if (fs.access('/usr/bin/docker-compose', 'x'))
		push(candidates, 'docker-compose');

	for (let candidate in candidates) {
		let res = run_raw(sprintf('%s version --short', candidate));
		if (res.code == 0) {
			compose_bin_cache = candidate;
			return candidate;
		}
	}

	compose_bin_cache = false;

	return false;
}

function compose_shell(tail) {
	let bin = compose_bin();

	if (!bin)
		return null;

	let env = 'PATH=/usr/sbin:/usr/bin:/sbin:/bin';
	let host = docker_host();

	if (host)
		env += ' DOCKER_HOST=' + shq(host);

	return sprintf('%s %s %s', env, bin, tail);
}

function run_raw(cmd) {
	let proc = fs.popen(sprintf('%s 2>&1; echo "%s$?"', cmd, EXIT_MARKER), 'r');

	if (!proc)
		return { code: -1, output: 'Failed to start command' };

	let out = proc.read('all');
	proc.close();

	out = out ?? '';

	let code = -1;
	let idx = rindex(out, EXIT_MARKER);

	if (idx != -1) {
		code = int(substr(out, idx + length(EXIT_MARKER)));
		out = substr(out, 0, idx);
	}

	return { code: code, output: out };
}

function build_cmd(dir, command, args) {
	let tail = command;

	if (PROGRESS_COMMANDS[command])
		tail = '--progress plain ' + tail;

	for (let arg in args)
		tail += ' ' + shq(arg);

	let shell = compose_shell(tail);

	if (!shell)
		return null;

	// compose discovers the project files in the working directory
	return sprintf('cd %s && %s', shq(dir), shell);
}

function parse_json_lines(output) {
	let items = [];

	for (let line in split(output, /\r?\n/)) {
		line = trim(line);
		if (!line)
			continue;

		try {
			push(items, json(line));
		}
		catch {
			/* skip invalid lines */
		}
	}

	return items;
}

function parse_json(output) {
	output = trim(output);

	if (!output)
		return null;

	try {
		return json(output);
	}
	catch {
		return null;
	}
}

function prune_jobs() {
	let now = time();

	for (let name in (fs.lsdir(JOB_DIR) ?? [])) {
		let dir = JOB_DIR + '/' + name;

		if (!is_dir(dir) || !fs.access(dir + '/status', 'f'))
			continue;

		let st = fs.stat(dir);
		let mtime = (st && st.mtime) ? st.mtime : now;

		if (now - mtime > JOB_MAX_AGE)
			rm_rf(dir);
	}
}

function request_args(request) {
	return (request && request.args) ? request.args : {};
}

function check_command(args) {
	if (!ALLOWED_COMMANDS[args.command])
		return 'Command not allowed';

	if (!valid_args(args.args))
		return 'Invalid command arguments';

	return null;
}


const compose_methods = {

	version: {
		args: {},
		call: function() {
			let bin = compose_bin();

			if (!bin)
				return { available: false, error: 'docker compose is not installed' };

			let res = run_raw(sprintf('%s version --short', bin));

			return {
				available: res.code == 0,
				client: bin,
				version: trim(res.output),
				output: res.output,
			};
		}
	},

	// Projects found on disk, enriched with the runtime state reported by
	// `docker compose ls`
	projects: {
		args: {},
		call: function() {
			let base = base_dir();
			ensure_dir(base);

			let projects = [];

			for (let name in (fs.lsdir(base) ?? [])) {
				let path = base + '/' + name;

				if (!is_dir(path))
					continue;

				let files = [];
				for (let file in COMPOSE_FILES) {
					if (is_file(path + '/' + file))
						push(files, file);
				}

				let st = fs.stat(path);

				push(projects, {
					name: name,
					path: path,
					files: files,
					env: is_file(path + '/.env'),
					mtime: (st && st.mtime) ? st.mtime : null,
					runtime: null,
				});
			}

			let shell = compose_shell('ls --all --format json');

			if (shell) {
				let res = run_raw(shell);
				let entries = (res.code == 0) ? parse_json(res.output) : null;

				if (type(entries) != 'array')
					entries = (res.code == 0) ? parse_json_lines(res.output) : [];

				for (let entry in entries) {
					if (!entry || type(entry) != 'object')
						continue;

					let config_files = [];
					for (let file in split(`${entry.ConfigFiles ?? ''}`, ',')) {
						file = trim(file);
						if (file)
							push(config_files, file);
					}

					for (let project in projects) {
						let match_found = false;

						for (let file in config_files) {
							if (fs.dirname(file) == project.path)
								match_found = true;
						}

						if (match_found) {
							project.runtime = {
								name: entry.Name,
								status: entry.Status,
								config_files: config_files,
							};
						}
					}
				}
			}

			return {
				dir: base,
				projects: projects,
				compose_available: shell ? true : false,
			};
		}
	},

	files: {
		args: { name: '' },
		call: function(request) {
			let args = request_args(request);
			let dir = project_dir(args.name);

			if (!dir)
				return { error: 'Invalid project' };

			let files = [];

			for (let name in (fs.lsdir(dir) ?? [])) {
				let path = dir + '/' + name;

				if (!is_file(path))
					continue;

				let st = fs.stat(path);

				push(files, {
					name: name,
					size: (st && st.size) ? st.size : null,
					mtime: (st && st.mtime) ? st.mtime : null,
				});
			}

			return { name: args.name, path: dir, files: files };
		}
	},

	read: {
		args: { name: '', file: '' },
		call: function(request) {
			let args = request_args(request);
			let path = project_file(args.name, args.file);

			if (!path)
				return { error: 'Invalid file' };

			if (!is_file(path))
				return { error: 'File not found' };

			let st = fs.stat(path);

			if (st && st.size && st.size > FILE_LIMIT)
				return { error: 'File is too large to be edited here' };

			let content = fs.readfile(path);

			if (content == null)
				return { error: 'Failed to read file' };

			return { name: args.name, file: args.file, content: content };
		}
	},

	write: {
		args: { name: '', file: '', content: '' },
		call: function(request) {
			let args = request_args(request);
			let path = project_file(args.name, args.file);

			if (!path)
				return { error: 'Invalid file' };

			let content = `${args.content ?? ''}`;

			if (length(content) > FILE_LIMIT)
				return { error: 'File is too large' };

			if (fs.writefile(path, content) == null)
				return { error: 'Failed to write file' };

			return { name: args.name, file: args.file, written: length(content) };
		}
	},

	create: {
		args: { name: '', file: DEFAULT_COMPOSE_FILE, content: '' },
		call: function(request) {
			let args = request_args(request);

			if (!valid_name(args.name))
				return { error: 'Invalid project name' };

			let file = args.file ? args.file : DEFAULT_COMPOSE_FILE;

			if (!valid_file(file))
				return { error: 'Invalid file name' };

			let base = base_dir();
			let dir = base + '/' + args.name;

			if (fs.access(dir, 'f'))
				return { error: 'Project already exists' };

			if (!ensure_dir(dir))
				return { error: 'Failed to create project directory' };

			let content = `${args.content ?? ''}`;

			if (fs.writefile(dir + '/' + file, content) == null)
				return { error: 'Failed to write compose file' };

			return { name: args.name, path: dir, file: file };
		}
	},

	remove: {
		args: { name: '' },
		call: function(request) {
			let args = request_args(request);
			let dir = project_dir(args.name);

			if (!dir)
				return { error: 'Invalid project' };

			if (!rm_rf(dir))
				return { error: 'Failed to remove project directory' };

			return { name: args.name, removed: true };
		}
	},

	// Containers of a project (`docker compose ps --all --format json`)
	ps: {
		args: { name: '', all: true },
		call: function(request) {
			let args = request_args(request);
			let dir = project_dir(args.name);

			if (!dir)
				return { error: 'Invalid project' };

			let cmd = build_cmd(dir, 'ps', args.all === false ? [ '--format', 'json' ] : [ '--all', '--format', 'json' ]);

			if (!cmd)
				return { error: 'docker compose is not installed' };

			let res = run_raw(cmd);

			return {
				code: res.code,
				containers: parse_json_lines(res.output),
				output: res.output,
			};
		}
	},

	// Validate/inspect the resolved compose model
	config: {
		args: { name: '', mode: 'json' },
		call: function(request) {
			let args = request_args(request);
			let dir = project_dir(args.name);

			if (!dir)
				return { error: 'Invalid project' };

			let modes = {
				json: [ '--format', 'json' ],
				services: [ '--services' ],
				images: [ '--images' ],
				volumes: [ '--volumes' ],
				networks: [ '--networks' ],
				profiles: [ '--profiles' ],
				variables: [ '--variables' ],
				quiet: [ '--quiet' ],
			};

			let mode = args.mode ? args.mode : 'json';

			if (!modes[mode])
				return { error: 'Invalid config mode' };

			let cmd = build_cmd(dir, 'config', modes[mode]);

			if (!cmd)
				return { error: 'docker compose is not installed' };

			let res = run_raw(cmd);
			let out = { code: res.code, output: res.output, valid: res.code == 0 };

			if (mode == 'json')
				out.model = parse_json(res.output);
			else
				out.items = split(trim(res.output), /\r?\n/);

			return out;
		}
	},

	// Run a short command and wait for it to finish
	run: {
		args: { name: '', command: '', args: [] },
		call: function(request) {
			let args = request_args(request);
			let err = check_command(args);

			if (err)
				return { error: err };

			let dir = project_dir(args.name);

			if (!dir)
				return { error: 'Invalid project' };

			let cmd = build_cmd(dir, args.command, args.args ?? []);

			if (!cmd)
				return { error: 'docker compose is not installed' };

			let res = run_raw(cmd);

			return { code: res.code, output: res.output };
		}
	},

	// Detach a long running command into a job writing to a log file
	job_start: {
		args: { name: '', command: '', args: [] },
		call: function(request) {
			let args = request_args(request);
			let err = check_command(args);

			if (err)
				return { error: err };

			let dir = project_dir(args.name);

			if (!dir)
				return { error: 'Invalid project' };

			let cmd = build_cmd(dir, args.command, args.args ?? []);

			if (!cmd)
				return { error: 'docker compose is not installed' };

			ensure_dir(JOB_DIR);
			prune_jobs();

			let jobdir = fs.mkdtemp(JOB_DIR + '/job.XXXXXX');

			if (!jobdir)
				return { error: 'Failed to create job directory' };

			let id = fs.basename(jobdir);
			let script = jobdir + '/run.sh';
			let log = jobdir + '/output.log';
			let status = jobdir + '/status';
			let pidfile = jobdir + '/pid';

			let body = sprintf(
				'#!/bin/sh\n' +
				'echo $$ > %s\n' +
				'cd %s || { echo "cannot enter project directory"; echo 127 > %s; exit 127; }\n' +
				'%s\n' +
				'rc=$?\n' +
				'echo "$rc" > %s\n' +
				'exit $rc\n',
				shq(pidfile), shq(dir), shq(status), cmd, shq(status)
			);

			if (fs.writefile(script, body) == null)
				return { error: 'Failed to write job script' };

			fs.chmod(script, 0o755);

			fs.writefile(log, sprintf('$ docker compose %s %s\n', args.command, join(' ', args.args ?? [])));

			let launcher = sprintf('setsid %s </dev/null >>%s 2>&1 &', shq(script), shq(log));

			if (!fs.access('/usr/bin/setsid', 'x') && !fs.access('/bin/setsid', 'x'))
				launcher = sprintf('nohup %s </dev/null >>%s 2>&1 &', shq(script), shq(log));

			let proc = fs.popen(launcher, 'r');

			if (proc) {
				proc.read('all');
				proc.close();
			}

			return {
				job: id,
				name: args.name,
				command: args.command,
				args: args.args ?? [],
			};
		}
	},

	job_status: {
		args: { job: '' },
		call: function(request) {
			let args = request_args(request);

			if (!valid_job(args.job))
				return { error: 'Invalid job id' };

			let dir = JOB_DIR + '/' + args.job;

			if (!is_dir(dir))
				return { error: 'Unknown job' };

			let log = fs.readfile(dir + '/output.log') ?? '';

			if (length(log) > LOG_LIMIT)
				log = substr(log, length(log) - LOG_LIMIT);

			let running = true;
			let code = null;
			let status = fs.readfile(dir + '/status');

			if (status != null && trim(status) != '') {
				running = false;
				code = int(trim(status));
			}
			else {
				let pid = trim(fs.readfile(dir + '/pid') ?? '');

				if (pid && !fs.access('/proc/' + pid, 'f')) {
					running = false;
					code = -1;
					fs.writefile(dir + '/status', '-1\n');
					log += '\n[process terminated]\n';
				}
			}

			return { job: args.job, running: running, code: code, log: log };
		}
	},

	job_cancel: {
		args: { job: '' },
		call: function(request) {
			let args = request_args(request);

			if (!valid_job(args.job))
				return { error: 'Invalid job id' };

			let dir = JOB_DIR + '/' + args.job;

			if (!is_dir(dir))
				return { error: 'Unknown job' };

			let pid = trim(fs.readfile(dir + '/pid') ?? '');

			if (pid && match(pid, /^[0-9]+$/) != null) {
				run_raw(sprintf('kill -TERM -%s 2>/dev/null; kill -TERM %s 2>/dev/null', pid, pid));
			}

			return { job: args.job, cancelled: true };
		}
	},
};

const methods = {
	'docker.compose': compose_methods,
};

// CLI test mode - check if script is run directly (not loaded by rpcd)
if (caller != 'rpcd') {
	// Usage: ./docker_compose_rpc.uc <method> [json-args]
	// Example: ./docker_compose_rpc.uc ps '{"name":"myproject"}'
	const scr_name = split(SCRIPT_NAME, '/')[-1] || 'docker_compose_rpc.uc';

	if (length(ARGV) < 1) {
		print(`Usage: ${scr_name} <method> [json-args]\n`);
		print("Available methods:\n");

		for (let name, info in compose_methods) {
			let sig = name;
			if (info && info.args) {
				try {
					sig = `${sig} ${sprintf('\'%J\'', info.args)}`;
				}
				catch {
					sig = `${sig} <args>`;
				}
			}
			print(`  docker.compose.${sig}\n`);
		}

		print("\nExamples:\n");
		print(`  ${scr_name} version\n`);
		print(`  ${scr_name} projects\n`);
		print(`  ${scr_name} ps '{"name":"myproject"}'\n`);
		print(`  ${scr_name} job_start '{"name":"myproject","command":"up","args":["-d"]}'\n`);
		exit(1);
	}

	const method_name = ARGV[0];

	if (!compose_methods[method_name])
		die(`Unknown method: docker.compose.${method_name}\n`);

	let cli_args = {};

	if (length(ARGV) > 1) {
		try {
			cli_args = json(ARGV[1]);
		}
		catch (e) {
			die(`Invalid JSON args: ${e}\n`);
		}
	}

	const result = compose_methods[method_name].call({ args: cli_args });

	print(result, "\n");
	exit(0);
};

return methods;
