// Copyright 2026
// Docker Compose management for luci-app-dockerman
// Licensed to the public under the AGPL-3.0 license.

'use strict';

import * as fs from 'fs';
import { cursor } from 'uci';
import * as ds from 'luci.docker_socket';

const DOCKER_BIN      = '/usr/bin/docker';
const COMPOSE_PLUGIN  = '/usr/lib/docker/cli-plugins/docker-compose';
const JOB_RUNNER      = '/usr/libexec/dockerman/compose-job.uc';
const UCODE_BIN       = '/usr/bin/ucode';
const JOB_ROOT        = '/var/run/dockerman/compose';
const EMPTY_DIR       = '/var/run/dockerman/empty';
const CONFIG          = 'dockerman';
const SECTION         = 'compose';

const DEFAULT_ROOTS         = [ '/opt/docker-compose' ];
const DEFAULT_BACKUP_KEEP   = 10;
const DEFAULT_JOB_KEEP_HOURS = 24;
const DEFAULT_LOG_MAX_BYTES = 4194304;

const MAX_SCAN_DEPTH  = 3;
const MAX_SCAN_DIRS   = 400;
const MAX_FILE_BYTES  = 524288;
const MAX_JOB_CHUNK   = 262144;

const BACKUP_ROOT       = '/etc/dockerman/compose-backups';
const MAX_EDIT_BYTES    = 1048576;
const MAX_DIFF_BYTES    = 262144;
const MAX_COPY_FILES    = 2000;
const MAX_COPY_BYTES    = 52428800;
const MAX_COPY_FILE_SIZE = 16777216;
const URL_TIMEOUT       = 15;

const DEFAULT_COMPOSE = `services:
  app:
    image: nginx:alpine
    restart: unless-stopped
`;

let tmp_seq = 0;

const COMPOSE_FILE_NAMES = [
	'compose.yaml', 'compose.yml',
	'docker-compose.yaml', 'docker-compose.yml'
];

const PROJECT_RE = /^[a-z0-9][a-z0-9_-]{0,62}$/;
const SERVICE_RE = /^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}$/;
const PROFILE_RE = /^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$/;
const JOB_RE     = /^[0-9]{8,}-[0-9]{1,2}$/;
const FILE_RE    = /^(compose|docker-compose)(\.[A-Za-z0-9_-]+)?\.ya?ml$|^\.env(\.[A-Za-z0-9._-]+)?$/;

const ACTIONS = [ 'start', 'stop', 'restart', 'pause', 'unpause', 'kill' ];
const JOB_ACTIONS = [ 'up', 'down', 'update', 'scale', 'logs', 'watch', 'publish' ];

function err(code, message) {
	return { code: code, body: { message: message } };
}

function basename(path) {
	while (length(path) > 1 && substr(path, -1) == '/')
		path = substr(path, 0, length(path) - 1);

	let idx = rindex(path, '/');
	return (idx >= 0) ? substr(path, idx + 1) : path;
}

function dirname(path) {
	while (length(path) > 1 && substr(path, -1) == '/')
		path = substr(path, 0, length(path) - 1);

	let idx = rindex(path, '/');
	return (idx <= 0) ? '/' : substr(path, 0, idx);
}

function read_text(path) {
	try {
		return fs.readfile(path);
	}
	catch (e) {
		return null;
	}
}

function read_json(path, fallback) {
	let text = read_text(path);

	if (text == null)
		return fallback;

	try {
		return json(text);
	}
	catch (e) {
		return fallback;
	}
}

function stat_path(path) {
	return fs.stat(path);
}

function is_file(path) {
	let st = stat_path(path);
	return st && st.type == 'file';
}

function is_dir(path) {
	let st = stat_path(path);
	return st && st.type == 'directory';
}

function mkdir_p(path, mode) {
	let parts = split(path, '/');
	let cur = '';

	for (let part in parts) {
		if (part == '')
			continue;

		cur += '/' + part;

		if (!is_dir(cur)) {
			try {
				fs.mkdir(cur, mode);
			}
			catch (e) {
			}
		}
	}
}

function find_bin(candidates) {
	for (let path in candidates) {
		try {
			if (fs.access(path, 'x'))
				return path;
		}
		catch (e) {
		}
	}

	return null;
}

function timeout_bin() {
	return find_bin([ '/usr/bin/timeout', '/bin/timeout' ]);
}

function kill_bin() {
	return find_bin([ '/bin/kill', '/usr/bin/kill' ]) || '/bin/kill';
}

function setsid_bin() {
	return find_bin([ '/usr/bin/setsid', '/bin/setsid' ]);
}

// ucode's fs.popen() takes a command string, not an argv array, so every
// argument is single-quoted here and nothing user supplied is ever parsed
// by the shell.
export function shell_quote(arg) {
	return "'" + replace(`${arg}`, "'", "'\\''") + "'";
}

export function shell_join(argv) {
	return join(' ', map(argv, shell_quote));
}

function run_capture(argv, timeout_sec) {
	let cmd = [];
	let tb = (timeout_sec > 0) ? timeout_bin() : null;

	if (tb)
		push(cmd, tb, `${timeout_sec}`);

	for (let a in argv)
		push(cmd, a);

	// Merge stderr into stdout without interpolating any user supplied value
	// into the shell command itself. All actual arguments are passed as
	// positional parameters.
	let shell = [ '/bin/sh', '-c', 'exec "$@" 2>&1', 'sh' ];

	for (let a in cmd)
		push(shell, a);

	let output = '';
	let code = 127;

	try {
		let proc = fs.popen(shell_join(shell), 'r');

		if (!proc)
			die(fs.error() ?? 'popen failed');

		output = proc.read('all') || '';
		code = proc.close();
	}
	catch (e) {
		return { code: 127, output: `${e}` };
	}

	return { code: (code == null) ? 127 : code, output: output };
}

function json_from_output(text) {
	text = trim(text);

	try {
		return json(text);
	}
	catch (e) {
	}

	let start = index(text, '[');
	let end = rindex(text, ']');

	if (start >= 0 && end > start) {
		try {
			return json(substr(text, start, end - start + 1));
		}
		catch (e) {
		}
	}

	start = index(text, '{');
	end = rindex(text, '}');

	if (start >= 0 && end > start) {
		try {
			return json(substr(text, start, end - start + 1));
		}
		catch (e) {
		}
	}

	return null;
}

function tmp_path(prefix) {
	let path;

	while (true) {
		path = `/tmp/${prefix}-${time()}-${tmp_seq++}`;

		if (!fs.lstat(path))
			break;
	}

	return path;
}

// Like run_capture(), but keeps stderr separate so JSON output on stdout is
// never corrupted by warnings.
function run_capture_split(argv, timeout_sec) {
	let errfile = tmp_path('dockerman-err');
	let cmd = [];
	let tb = (timeout_sec > 0) ? timeout_bin() : null;

	if (tb)
		push(cmd, tb, `${timeout_sec}`);

	for (let a in argv)
		push(cmd, a);

	let shell = [ '/bin/sh', '-c', 'err="$1"; shift; exec "$@" 2>"$err"', 'sh', errfile ];

	for (let a in cmd)
		push(shell, a);

	let output = '';
	let code = 127;

	try {
		let proc = fs.popen(shell_join(shell), 'r');

		if (!proc)
			die(fs.error() ?? 'popen failed');

		output = proc.read('all') || '';
		code = proc.close();
	}
	catch (e) {
		output = `${e}`;
	}

	let error = read_text(errfile) ?? '';

	try { fs.unlink(errfile); } catch (e) { }

	return { code: (code == null) ? 127 : code, output: output, error: error };
}

function version_ge(a, b) {
	let pa = split(a, '.');
	let pb = split(b, '.');

	for (let i = 0; i < length(pb); i++) {
		let va = int(pa[i] ?? 0);
		let vb = int(pb[i] ?? 0);

		if (va != vb)
			return va > vb;
	}

	return true;
}

function normalize_name(name) {
	let value = lc(trim(name ?? ''));

	value = replace(value, /[^a-z0-9_-]+/g, '-');
	value = replace(value, /^[^a-z0-9]+/, '');

	if (length(value) > 63)
		value = substr(value, 0, 63);

	return value || 'compose-project';
}

function valid_project(name) {
	return (type(name) == 'string') && match(name, PROJECT_RE);
}

function clean_roots(raw) {
	let roots = [];

	if (type(raw) == 'string')
		raw = [ raw ];

	if (type(raw) != 'array')
		return roots;

	for (let entry in raw) {
		if (type(entry) != 'string')
			continue;

		let path = trim(entry);

		if (substr(path, 0, 1) != '/')
			continue;

		while (length(path) > 1 && substr(path, -1) == '/')
			path = substr(path, 0, length(path) - 1);

		if (path == '' || path == '/')
			continue;

		// Never manage projects inside system directories or via . / ..
		if (match(path, /(^|\/)\.\.?(\/|$)/) ||
		    match(path, /^\/(bin|dev|etc|lib|lib64|proc|rom|sbin|sys|usr|www|tmp|var)(\/|$)/))
			continue;

		if (index(roots, path) < 0)
			push(roots, path);
	}

	return roots;
}

function uci_get(ctx, name) {
	let value = ctx.get(CONFIG, SECTION, name);

	if (value == null) {
		let sid = ctx.get_first(CONFIG, 'compose');

		if (sid)
			value = ctx.get(CONFIG, sid, name);
	}

	return value;
}

export function settings() {
	let roots = null;
	let backup_keep = DEFAULT_BACKUP_KEEP;
	let job_keep_hours = DEFAULT_JOB_KEEP_HOURS;
	let log_max_bytes = DEFAULT_LOG_MAX_BYTES;
	let ctx = cursor();

	try {
		ctx.load(CONFIG);

		roots = uci_get(ctx, 'roots');

		let bk = uci_get(ctx, 'backup_keep');
		if (bk != null && int(bk) > 0)
			backup_keep = min(int(bk), 100);

		let jk = uci_get(ctx, 'job_keep_hours');
		if (jk != null && int(jk) > 0)
			job_keep_hours = min(int(jk), 720);

		let lm = uci_get(ctx, 'log_max_bytes');
		if (lm != null && int(lm) >= 65536)
			log_max_bytes = min(int(lm), 16777216);
	}
	catch (e) {
	}

	try {
		ctx.unload();
	}
	catch (e) {
	}

	roots = clean_roots(roots);

	if (!length(roots))
		roots = DEFAULT_ROOTS;

	return {
		roots: roots,
		backup_keep: backup_keep,
		job_keep_hours: job_keep_hours,
		log_max_bytes: log_max_bytes
	};
}

export function settings_get() {
	return { code: 200, body: settings() };
}

export function settings_set(args) {
	args = (type(args) == 'object') ? args : {};

	let roots = (args.roots != null) ? clean_roots(args.roots) : settings().roots;

	if (!length(roots))
		return err(400, 'At least one project root is required');

	let backup_keep = int(args.backup_keep ?? settings().backup_keep);
	let job_keep_hours = int(args.job_keep_hours ?? settings().job_keep_hours);
	let log_max_bytes = int(args.log_max_bytes ?? settings().log_max_bytes);

	if (backup_keep < 1 || backup_keep > 100)
		return err(400, 'backup_keep must be between 1 and 100');

	if (job_keep_hours < 1 || job_keep_hours > 720)
		return err(400, 'job_keep_hours must be between 1 and 720');

	if (log_max_bytes < 65536 || log_max_bytes > 16777216)
		return err(400, 'log_max_bytes must be between 65536 and 16777216');

	let ctx = cursor();

	try {
		ctx.load(CONFIG);

		let sid = ctx.get_first(CONFIG, 'compose');

		if (!sid)
			sid = ctx.add(CONFIG, 'compose');

		ctx.set(CONFIG, sid, 'roots', roots);
		ctx.set(CONFIG, sid, 'backup_keep', `${backup_keep}`);
		ctx.set(CONFIG, sid, 'job_keep_hours', `${job_keep_hours}`);
		ctx.set(CONFIG, sid, 'log_max_bytes', `${log_max_bytes}`);
		ctx.commit(CONFIG);
	}
	catch (e) {
		try { ctx.unload(); } catch (e2) { }
		return err(500, `Failed to save settings: ${e}`);
	}

	try { ctx.unload(); } catch (e) { }

	return { code: 200, body: settings() };
}

export function docker_host() {
	if (type(ds.get_docker_host) == 'function')
		return ds.get_docker_host();

	return 'unix:///var/run/docker.sock';
}

function within_roots(path, roots) {
	let real;

	try {
		real = fs.realpath(path);
	}
	catch (e) {
		return false;
	}

	for (let root in roots) {
		let rr;

		try {
			rr = fs.realpath(root);
		}
		catch (e) {
			continue;
		}

		if (real == rr || substr(real, 0, length(rr) + 1) == rr + '/')
			return true;
	}

	return false;
}

function project_files(dir) {
	let files = [];

	for (let name in COMPOSE_FILE_NAMES) {
		if (is_file(`${dir}/${name}`))
			push(files, name);
	}

	let names = fs.lsdir(dir);

	if (type(names) == 'array') {
		for (let name in names) {
			if (match(name, /^\.env(\.[A-Za-z0-9._-]+)?$/) && is_file(`${dir}/${name}`))
				push(files, name);
		}
	}

	return files;
}

function read_metadata(dir) {
	let meta = read_json(`${dir}/.dockerman/project.json`, {});

	return (type(meta) == 'object') ? meta : {};
}

function name_from_compose_file(path) {
	let text = read_text(path);

	if (type(text) != 'string')
		return null;

	for (let line in split(text, '\n')) {
		line = replace(line, '\r', '');

		// Only a top-level key may declare the project name; nested `name:`
		// entries (volumes, networks, ...) must not be considered.
		if (substr(line, 0, 5) != 'name:')
			continue;

		let value = trim(substr(line, 5));
		let quote = substr(value, 0, 1);

		if (quote == '"' || quote == "'") {
			let end = index(substr(value, 1), quote);

			if (end < 0)
				continue;

			value = substr(value, 1, end);
		}
		else {
			let hash = index(value, '#');

			if (hash >= 0)
				value = trim(substr(value, 0, hash));
		}

		value = lc(value);

		if (match(value, PROJECT_RE))
			return value;
	}

	return null;
}

function has_top_level_services(text) {
	for (let line in split(text, '\n')) {
		line = replace(line, '\r', '');

		if (substr(line, 0, 9) == 'services:')
			return true;
	}

	return false;
}

function project_main_file(dir) {
	for (let name in COMPOSE_FILE_NAMES) {
		if (is_file(`${dir}/${name}`))
			return name;
	}

	return null;
}

function real_key(dir) {
	if (!dir)
		return null;

	try {
		return fs.realpath(dir);
	}
	catch (e) {
		return dir;
	}
}

function scan_roots(roots) {
	let projects = [];
	let seen = {};
	let visited = 0;

	function walk(dir, depth) {
		if (visited++ > MAX_SCAN_DIRS)
			return;

		let key = real_key(dir);

		if (key in seen)
			return;

		seen[key] = true;

		let main = project_main_file(dir);

		if (main) {
			let meta = read_metadata(dir);
			let files = project_files(dir);
			let name = valid_project(meta.name) ? meta.name
				: (name_from_compose_file(`${dir}/${main}`) || normalize_name(basename(dir)));

			push(projects, {
				name: name,
				dir: dir,
				files: files,
				main_file: main,
				config_files: [],
				status: '',
				started: false,
				service_count: 0,
				source: 'scan',
				external: false,
				writable: true,
				missing_files: false
			});
		}

		if (depth >= MAX_SCAN_DEPTH)
			return;

		let names = fs.lsdir(dir);

		if (type(names) != 'array')
			return;

		for (let name in names) {
			if (substr(name, 0, 1) == '.')
				continue;

			if (name == 'node_modules' || name == 'lost+found')
				continue;

			let path = `${dir}/${name}`;
			let st;

			try {
				st = fs.lstat(path);
			}
			catch (e) {
				continue;
			}

			// Never follow symlinked directories while scanning: they may
			// escape the configured roots.
			if (!st || st.type != 'directory')
				continue;

			walk(path, depth + 1);
		}
	}

	for (let root in roots) {
		if (is_dir(root))
			walk(root, 1);
	}

	return projects;
}

export function compose_ls() {
	let argv = [ DOCKER_BIN, '-H', docker_host(), 'compose', 'ls', '--all', '--format', 'json' ];
	let result = run_capture(argv, 15);

	if (result.code != 0)
		return { ok: false, error: trim(result.output) || 'docker compose ls failed', projects: [] };

	let data = json_from_output(result.output);

	if (type(data) != 'array')
		return { ok: false, error: 'Invalid JSON output from docker compose ls', projects: [] };

	return { ok: true, projects: data };
}

export function list_projects() {
	let conf = settings();
	let ls = compose_ls();
	let records = [];
	let index = {};

	function add(record) {
		let key = record.dir ? real_key(record.dir) : `name:${record.name}`;

		if (key in index) {
			let existing = index[key];

			existing.source = 'both';
			existing.started = existing.started || record.started;
			existing.status = record.status || existing.status;
			existing.service_count = record.service_count || existing.service_count;

			if (length(record.config_files))
				existing.config_files = record.config_files;

			if (!length(existing.files) && length(record.files))
				existing.files = record.files;

			if (!existing.main_file && record.main_file)
				existing.main_file = record.main_file;

			existing.writable = existing.writable || record.writable;
			existing.missing_files = existing.missing_files && record.missing_files;

			return;
		}

		index[key] = record;
		push(records, record);
	}

	for (let entry in ls.projects) {
		if (type(entry) != 'object')
			continue;

		let config_files = [];

		if (type(entry.ConfigFiles) == 'string') {
			for (let file in split(entry.ConfigFiles, ',')) {
				file = trim(file);

				if (file != '')
					push(config_files, file);
			}
		}

		let dir = length(config_files) ? dirname(config_files[0]) : null;
		let name = trim(entry.Name ?? '');

		if (!valid_project(name))
			name = dir ? normalize_name(basename(dir)) : 'compose-project';

		let status = trim(entry.Status ?? '');
		let m = match(status, /running\(([0-9]+)\)/);
		let files = [];

		for (let file in config_files)
			push(files, basename(file));

		let main = dir ? project_main_file(dir) : null;

		add({
			name: name,
			dir: dir,
			files: files,
			main_file: main || (length(files) ? files[0] : null),
			config_files: config_files,
			status: status,
			started: (m != null && int(m[1]) > 0),
			service_count: m ? int(m[1]) : 0,
			source: 'daemon',
			external: dir ? !within_roots(dir, conf.roots) : true,
			writable: dir ? within_roots(dir, conf.roots) : false,
			missing_files: dir ? (main == null) : true
		});
	}

	for (let record in scan_roots(conf.roots))
		add(record);

	let name_count = {};

	for (let record in records)
		name_count[record.name] = (name_count[record.name] ?? 0) + 1;

	for (let record in records)
		record.duplicate = (name_count[record.name] > 1);

	sort(records, function(a, b) {
		if (a.started != b.started)
			return a.started ? -1 : 1;

		return (a.name < b.name) ? -1 : ((a.name > b.name) ? 1 : 0);
	});

	return {
		code: 200,
		body: {
			daemon: ls.ok,
			error: ls.ok ? null : ls.error,
			roots: conf.roots,
			projects: records
		}
	};
}

export function resolve_project(name) {
	if (!valid_project(name))
		return { error: 'Invalid project name' };

	let body = list_projects().body;
	let hits = [];

	for (let project in body.projects) {
		if (project.name == name)
			push(hits, project);
	}

	if (!length(hits))
		return { error: 'Project not found' };

	if (length(hits) > 1)
		return { error: 'Project name is ambiguous, rename one of the projects first' };

	return { project: hits[0] };
}

export function project_info(name) {
	let resolved = resolve_project(trim(name ?? ''));

	if (resolved.error)
		return err(404, resolved.error);

	return { code: 200, body: resolved.project };
}

function sanitize_services(services) {
	let result = [];

	if (services == null)
		return result;

	if (type(services) != 'array')
		return null;

	for (let service in services) {
		if (type(service) != 'string')
			continue;

		service = trim(service);

		if (service == '')
			continue;

		if (!match(service, SERVICE_RE))
			return null;

		if (index(result, service) < 0)
			push(result, service);
	}

	return result;
}

function parse_profiles(value) {
	let result = [];

	if (value == null || value == '')
		return result;

	let list;

	if (type(value) == 'array')
		list = value;
	else if (type(value) == 'string')
		list = split(value, ',');
	else
		return null;

	for (let profile in list) {
		if (type(profile) != 'string')
			return null;

		profile = trim(profile);

		if (profile == '')
			continue;

		if (profile == '*') {
			if (index(result, '*') < 0)
				push(result, '*');

			continue;
		}

		if (!match(profile, PROFILE_RE))
			return null;

		if (index(result, profile) < 0)
			push(result, profile);
	}

	return result;
}

function real_file(path) {
	try {
		let real = fs.realpath(path);

		return (real && is_file(real)) ? real : null;
	}
	catch (e) {
		return null;
	}
}

// Return the Compose files actually used by a project, in loading order.
// Projects reported by `docker compose ls` carry the exact -f list; scanned
// projects fall back to the main file plus any default override file.
function compose_files(project) {
	let files = [];

	if (!project || !project.dir)
		return files;

	let dir = real_key(project.dir) ?? project.dir;
	let candidates = [];

	if (type(project.config_files) == 'array') {
		for (let file in project.config_files) {
			if (type(file) == 'string' && trim(file) != '')
				push(candidates, trim(file));
		}
	}

	if (!length(candidates)) {
		if (project.main_file)
			push(candidates, `${project.dir}/${project.main_file}`);

		for (let name in [
			'compose.override.yaml', 'compose.override.yml',
			'docker-compose.override.yaml', 'docker-compose.override.yml'
		])
			push(candidates, `${project.dir}/${name}`);
	}

	for (let path in candidates) {
		if (!match(path, /^\//))
			path = `${project.dir}/${path}`;

		let real = real_file(path);

		if (!real)
			continue;

		if (real != dir && index(real, dir + '/') != 0)
			continue;

		if (index(files, real) < 0)
			push(files, real);
	}

	return files;
}

// Compose files reported by the daemon must be real files inside the project
// directory; silently dropping them would run a different configuration.
function compose_file_error(project) {
	if (!project || type(project.config_files) != 'array' || !length(project.config_files))
		return null;

	let dir = real_key(project.dir) ?? project.dir;

	for (let file in project.config_files) {
		if (type(file) != 'string' || trim(file) == '')
			return 'Invalid Compose file path';

		let path = match(trim(file), /^\//) ? trim(file) : `${project.dir}/${trim(file)}`;
		let real = real_file(path);

		if (!real)
			return `Compose file not found: ${basename(path)}`;

		if (real != dir && index(real, dir + '/') != 0)
			return `Compose file is outside the project directory: ${file}`;
	}

	return null;
}

function safe_write(path, content, mode) {
	let st = fs.lstat(path);

	if (st && st.type != 'file')
		return false;

	let tmp = `${path}.dockerman-tmp`;
	let seq = 0;

	while (fs.lstat(tmp))
		tmp = `${path}.dockerman-tmp${++seq}`;

	try {
		if (!fs.writefile(tmp, content)) {
			try { fs.unlink(tmp); } catch (e2) { }
			return false;
		}

		try { fs.chmod(tmp, mode ?? 0o644); } catch (e) { }

		if (!fs.rename(tmp, path)) {
			try { fs.unlink(tmp); } catch (e2) { }
			return false;
		}
	}
	catch (e) {
		try { fs.unlink(tmp); } catch (e2) { }
		return false;
	}

	return true;
}

// Replace a top-level `name:` value without touching nested keys or comments.
function rewrite_compose_name(path, name) {
	let text = read_text(path);

	if (type(text) != 'string')
		return false;

	let lines = split(text, '\n');
	let out = [];
	let changed = false;

	for (let line in lines) {
		let cr = (substr(line, -1) == '\r') ? '\r' : '';
		let check = cr ? substr(line, 0, length(line) - 1) : line;

		if (substr(check, 0, 5) == 'name:' && trim(substr(check, 5)) != '') {
			push(out, `name: ${name}${cr}`);
			changed = true;
		}
		else {
			push(out, line);
		}
	}

	if (!changed)
		return true;

	let result = join('\n', out);

	if (substr(text, -1) == '\n')
		result += '\n';

	return safe_write(path, result, 0o644);
}

function rewrite_project_names(project, name) {
	for (let file in compose_files(project)) {
		if (!rewrite_compose_name(file, name))
			return false;
	}

	return true;
}

function base_command(project, progress, dry_run, options) {
	options = (type(options) == 'object') ? options : {};

	let argv = [ DOCKER_BIN, '-H', docker_host(), 'compose' ];
	let profiles = parse_profiles(options.profiles);

	if (type(profiles) == 'array') {
		for (let profile in profiles)
			push(argv, '--profile', profile);
	}

	if (dry_run)
		push(argv, '--dry-run');

	if (progress)
		push(argv, '--progress', 'json');

	push(argv, '--ansi', 'never');

	if (project.dir)
		push(argv, '--project-directory', project.dir);

	push(argv, '-p', project.name);

	for (let file in compose_files(project))
		push(argv, '-f', file);

	return argv;
}

function pull_policy(options) {
	let pull = options.pull;

	if (pull === true)
		return 'always';

	if (type(pull) == 'string') {
		pull = lc(trim(pull));

		if (index([ 'always', 'missing', 'never', 'build' ], pull) >= 0)
			return pull;
	}

	return null;
}

function build_up_command(project, options, services, dry_run) {
	let argv = base_command(project, true, dry_run, options);
	let policy = pull_policy(options);
	let scale = options.scale;

	push(argv, 'up', '-d');

	if (options.build === true)
		push(argv, '--build');

	if (policy)
		push(argv, '--pull', policy);

	if (options.force_recreate === true)
		push(argv, '--force-recreate');

	if (options.remove_orphans === true)
		push(argv, '--remove-orphans');

	if (options.wait === true) {
		push(argv, '--wait');

		let wait_timeout = int(options.wait_timeout ?? 0);

		if (wait_timeout > 0 && wait_timeout <= 3600)
			push(argv, '--wait-timeout', `${wait_timeout}`);
	}

	if (type(scale) == 'object') {
		for (let service, replicas in scale) {
			if (!match(service, SERVICE_RE))
				return null;

			let count = int(replicas);

			if (count < 0 || count > 100)
				return null;

			push(argv, '--scale', `${service}=${count}`);
		}
	}

	for (let service in services)
		push(argv, service);

	return argv;
}

function build_down_command(project, options, services, dry_run) {
	let argv = base_command(project, true, dry_run, options);

	push(argv, 'down');

	if (options.volumes === true)
		push(argv, '--volumes');

	if (options.remove_orphans === true)
		push(argv, '--remove-orphans');

	let images = options.images;

	if (images === true)
		images = 'local';

	if (type(images) == 'string') {
		images = lc(trim(images));

		if (index([ 'local', 'all' ], images) >= 0)
			push(argv, '--rmi', images);
	}

	for (let service in services)
		push(argv, service);

	return argv;
}

function build_commands(project, action, options, services, dry_run) {
	options = (type(options) == 'object') ? options : {};

	let file_error = compose_file_error(project);

	if (file_error)
		return { error: file_error };

	let profiles = parse_profiles(options.profiles);

	if (profiles == null)
		return { error: 'Invalid profile name' };

	options.profiles = profiles;

	let commands = [];

	if (action == 'up') {
		let cmd = build_up_command(project, options, services, dry_run);

		if (!cmd)
			return { error: 'Invalid scaling option' };

		push(commands, cmd);

		return { commands: commands, format: 'progress' };
	}

	if (action == 'down') {
		let cmd = build_down_command(project, options, services, dry_run);

		if (!cmd)
			return { error: 'Invalid down option' };

		push(commands, cmd);

		return { commands: commands, format: 'progress' };
	}

	if (action == 'update') {
		let pull = base_command(project, true, dry_run, options);

		push(pull, 'pull');

		for (let service in services)
			push(pull, service);

		let up = build_up_command(project, options, services, dry_run);

		if (!up)
			return { error: 'Invalid scaling option' };

		push(commands, pull, up);

		return { commands: commands, format: 'progress' };
	}

	if (action == 'scale') {
		let scale = options.scale;

		if (type(scale) != 'object' || !length(keys(scale)))
			return { error: 'No scaling targets specified' };

		let targets = [];
		let argv = base_command(project, true, false, options);

		push(argv, 'up', '-d', '--no-recreate');

		for (let service, replicas in scale) {
			if (!match(service, SERVICE_RE))
				return { error: 'Invalid service name' };

			let count = int(replicas);

			if (count < 0 || count > 100)
				return { error: 'Replica count must be between 0 and 100' };

			push(argv, '--scale', `${service}=${count}`);
			push(targets, service);
		}

		for (let service in targets)
			push(argv, service);

		push(commands, argv);

		return { commands: commands, format: 'progress' };
	}

	if (action == 'logs') {
		if (!project.dir || !project.main_file)
			return { error: 'No Compose file found for this project' };

		let tail = int(options.tail ?? 200);

		if (tail < 1)
			tail = 200;

		if (tail > 1000)
			tail = 1000;

		let argv = base_command(project, false, false, options);

		push(argv, 'logs', '--no-color', '--follow', '--tail', `${tail}`);

		for (let service in services)
			push(argv, service);

		push(commands, argv);

		return { commands: commands, format: 'text' };
	}

	if (action == 'watch') {
		if (!project.dir || !project.main_file)
			return { error: 'No Compose file found for this project' };

		let argv = base_command(project, false, false, options);

		push(argv, 'watch', '--no-up');

		for (let service in services)
			push(argv, service);

		push(commands, argv);

		return { commands: commands, format: 'text' };
	}

	if (action == 'publish') {
		if (!project.dir || !project.main_file)
			return { error: 'No Compose file found for this project' };

		let repository = trim(options.repository ?? '');

		if (!match(repository, /^[A-Za-z0-9][A-Za-z0-9._\/-]*(:[A-Za-z0-9._-]+)?$/))
			return { error: 'Invalid repository name' };

		let argv = base_command(project, false, false, options);

		push(argv, 'publish', '--yes');

		if (options.app === true)
			push(argv, '--app');

		push(argv, repository);

		push(commands, argv);

		return { commands: commands, format: 'text' };
	}

	return { error: 'Unsupported action' };
}

export function project_action(args) {
	args = (type(args) == 'object') ? args : {};

	let name = trim(args.project ?? '');
	let action = trim(args.action ?? '');

	if (!valid_project(name))
		return err(400, 'Invalid project name');

	if (index(ACTIONS, action) < 0)
		return err(400, 'Unsupported action');

	let resolved = resolve_project(name);

	if (resolved.error)
		return err(404, resolved.error);

	let services = sanitize_services(args.services);

	if (services == null)
		return err(400, 'Invalid service name');

	let profiles = parse_profiles(args.profiles);

	if (profiles == null)
		return err(400, 'Invalid profile name');

	let project = resolved.project;
	let has_config = project.dir && project.main_file;

	if (has_config) {
		let file_error = compose_file_error(project);

		if (file_error)
			return err(400, file_error);
	}

	// Projects without a Compose file (e.g. created by an external tool and
	// whose files are gone) cannot be loaded by the Compose CLI. Operate on the
	// labelled containers directly instead.
	if (!has_config) {
		let list = run_capture([
			DOCKER_BIN, '-H', docker_host(), 'ps', '-aq',
			'--filter', `label=com.docker.compose.project=${name}`
		], 10);

		if (list.code != 0)
			return { code: 500, body: { output: trim(list.output), exit: list.code } };

		let ids = [];

		for (let line in split(trim(list.output), '\n')) {
			line = trim(line);

			if (line != '')
				push(ids, line);
		}

		if (!length(ids))
			return { code: 200, body: { output: 'No containers found for this project', exit: 0 } };

		let argv = [ DOCKER_BIN, '-H', docker_host(), action ];

		if (action == 'stop' || action == 'restart')
			push(argv, '-t', '10');

		for (let id in ids)
			push(argv, id);

		let result = run_capture(argv, 30);

		return {
			code: (result.code == 0) ? 200 : 500,
			body: {
				output: trim(result.output),
				exit: result.code
			}
		};
	}

	let argv = base_command(project, false, false, { profiles: profiles });

	push(argv, action);

	if (action == 'stop' || action == 'restart')
		push(argv, '-t', '10');

	for (let service in services)
		push(argv, service);

	let result = run_capture(argv, 30);

	return {
		code: (result.code == 0) ? 200 : 500,
		body: {
			output: trim(result.output),
			exit: result.code
		}
	};
}

export function dry_run(args) {
	args = (type(args) == 'object') ? args : {};

	let name = trim(args.project ?? '');
	let action = trim(args.action ?? '');

	if (!valid_project(name))
		return err(400, 'Invalid project name');

	if (index(JOB_ACTIONS, action) < 0)
		return err(400, 'Unsupported action for preview');

	let resolved = resolve_project(name);

	if (resolved.error)
		return err(404, resolved.error);

	if ((action == 'up' || action == 'update') &&
	    (!resolved.project.dir || !resolved.project.main_file))
		return err(400, 'No Compose file found for this project');

	let services = sanitize_services(args.services);

	if (services == null)
		return err(400, 'Invalid service name');

	let built = build_commands(resolved.project, action, args.options, services, true);

	if (built.error)
		return err(400, built.error);

	let output = '';
	let exit = 0;

	for (let cmd in built.commands) {
		let result = run_capture(cmd, 30);

		output += result.output;

		if (result.code != 0) {
			exit = result.code;
			break;
		}
	}

	return { code: (exit == 0) ? 200 : 500, body: { output: trim(output), exit: exit } };
}

function job_dir(job) {
	return `${JOB_ROOT}/${job}`;
}

function read_status(dir) {
	let status = read_text(`${dir}/status`);

	return (status != null) ? trim(status) : 'unknown';
}

function read_exit(dir) {
	let text = read_text(`${dir}/exit`);

	if (text == null)
		return null;

	text = trim(text);

	return (text == '') ? null : int(text);
}

function read_pid(dir) {
	let text = read_text(`${dir}/pid`);

	return (text != null) ? int(trim(text)) : 0;
}

function pid_alive(pid) {
	if (!pid || pid <= 0)
		return false;

	let st = stat_path(`/proc/${pid}`);

	return st != null;
}

function proc_stat(pid) {
	let raw = read_text(`/proc/${pid}/stat`);

	if (raw == null)
		return null;

	// The comm field is wrapped in parentheses and may contain spaces,
	// so parse the remaining fields after the last ')'.
	let idx = rindex(raw, ')');

	if (idx < 0)
		return null;

	let fields = split(trim(substr(raw, idx + 1)), ' ');

	if (length(fields) < 3)
		return null;

	return { state: fields[0], pgrp: int(fields[2]) };
}

function is_job_process(pid) {
	let raw = read_text(`/proc/${pid}/cmdline`) ?? '';

	return index(raw, 'compose-job.uc') != -1;
}

function group_pids(pgid) {
	let pids = [];
	let names = fs.lsdir('/proc');

	if (type(names) != 'array')
		return pids;

	for (let name in names) {
		if (!match(name, /^[0-9]+$/))
			continue;

		let pid = int(name);

		if (pid == pgid || (proc_stat(pid)?.pgrp == pgid))
			push(pids, pid);
	}

	return pids;
}

function live_pids(pids) {
	let alive = [];

	for (let pid in pids) {
		let st = proc_stat(pid);

		if (st && st.state != 'Z')
			push(alive, pid);
	}

	return alive;
}

function signal_pids(pids, signal) {
	let failed = 0;

	for (let pid in pids) {
		if (system([ kill_bin(), signal, `${pid}` ]) != 0)
			failed++;
	}

	return failed;
}

function job_state(dir, meta) {
	let exit = read_exit(dir);
	let raw_status = read_status(dir);
	let created = int(meta.created ?? 0);
	let pid = read_pid(dir);
	let running = false;

	if (exit == null) {
		if (pid > 0)
			running = pid_alive(pid);
		else
			// The launcher has not written the PID yet; treat freshly created
			// jobs as starting instead of reporting them as lost.
			running = (raw_status == 'starting' && created > 0 && (time() - created) < 15);
	}

	let status;

	if (exit != null)
		status = (exit == 0) ? 'done' : 'failed';
	else if (running)
		status = (raw_status == 'starting') ? 'starting' : 'running';
	else
		status = 'lost';

	return { running: running, exit: exit, status: status, pid: pid };
}

function job_running(dir) {
	let meta = read_json(`${dir}/meta.json`, {});
	return job_state(dir, meta).running;
}

function job_size(dir) {
	let st = stat_path(`${dir}/log`);

	return st ? st.size : 0;
}

function job_summary(job) {
	let dir = job_dir(job);
	let meta = read_json(`${dir}/meta.json`, {});
	let state = job_state(dir, meta);

	return {
		id: job,
		project: meta.project ?? '',
		title: meta.title ?? job,
		action: meta.action ?? '',
		created: int(meta.created ?? 0),
		format: meta.format ?? 'text',
		status: state.status,
		running: state.running,
		exit: state.exit,
		size: job_size(dir)
	};
}

function rmrf(path) {
	let st = stat_path(path);

	if (!st)
		return;

	if (st.type == 'directory') {
		let names = fs.lsdir(path);

		if (type(names) == 'array') {
			for (let name in names)
				rmrf(`${path}/${name}`);
		}

		try { fs.rmdir(path); } catch (e) { }
	}
	else {
		try { fs.unlink(path); } catch (e) { }
	}
}

function cleanup_jobs(keep_hours) {
	let names = fs.lsdir(JOB_ROOT);

	if (type(names) != 'array')
		return;

	let cutoff = time() - keep_hours * 3600;

	for (let name in names) {
		if (!match(name, JOB_RE))
			continue;

		let dir = job_dir(name);
		let meta = read_json(`${dir}/meta.json`, {});
		let created = int(meta.created ?? 0);

		if (created > 0 && created < cutoff && !job_running(dir))
			rmrf(dir);
	}
}

function active_job(project) {
	let names = fs.lsdir(JOB_ROOT);

	if (type(names) != 'array')
		return null;

	for (let name in names) {
		if (!match(name, JOB_RE))
			continue;

		let dir = job_dir(name);

		if (!job_running(dir))
			continue;

		let meta = read_json(`${dir}/meta.json`, {});

		if (meta.project == project)
			return job_summary(name);
	}

	return null;
}

export function job_list(project) {
	let conf = settings();

	try { mkdir_p(JOB_ROOT, 0o755); } catch (e) { }

	cleanup_jobs(conf.job_keep_hours);

	let jobs = [];
	let names = fs.lsdir(JOB_ROOT);

	if (type(names) == 'array') {
		for (let name in names) {
			if (!match(name, JOB_RE))
				continue;

			let summary = job_summary(name);

			if (project && summary.project != project)
				continue;

			push(jobs, summary);
		}
	}

	sort(jobs, function(a, b) { return b.created - a.created; });

	if (length(jobs) > 100)
		jobs = slice(jobs, 0, 100);

	return { code: 200, body: { jobs: jobs } };
}

export function job_status(job) {
	if (!match(job ?? '', JOB_RE))
		return err(400, 'Invalid job id');

	if (!is_dir(job_dir(job)))
		return err(404, 'Job not found');

	return { code: 200, body: job_summary(job) };
}

// Avoid returning half of a UTF-8 sequence at the end of a chunk; the
// remainder is left for the next read.
function utf8_trim(data) {
	let len = length(data);

	if (!len)
		return data;

	let i = len - 1;
	let cont = 0;

	while (i >= 0 && (ord(substr(data, i, 1)) & 0xC0) == 0x80) {
		cont++;
		i--;
	}

	if (i < 0)
		return '';

	let lead = ord(substr(data, i, 1));
	let need = 0;

	if ((lead & 0x80) == 0)
		need = 0;
	else if ((lead & 0xE0) == 0xC0)
		need = 1;
	else if ((lead & 0xF0) == 0xE0)
		need = 2;
	else if ((lead & 0xF8) == 0xF0)
		need = 3;
	else
		return substr(data, 0, i);

	if (cont < need)
		return substr(data, 0, i);

	return data;
}

export function job_read(job, offset, max) {
	if (!match(job ?? '', JOB_RE))
		return err(400, 'Invalid job id');

	let dir = job_dir(job);

	if (!is_dir(dir))
		return err(404, 'Job not found');

	let size = job_size(dir);

	offset = int(offset ?? 0);
	max = int(max ?? 65536);

	if (offset < 0 || offset > size)
		offset = 0;

	if (max < 1)
		max = 1;

	if (max > MAX_JOB_CHUNK)
		max = MAX_JOB_CHUNK;

	let data = '';

	try {
		let file = fs.open(`${dir}/log`, 'r');

		file.seek(offset, 0);
		data = file.read(max) || '';
		file.close();
	}
	catch (e) {
	}

	data = utf8_trim(data);

	let summary = job_summary(job);
	let running = summary.running;

	return {
		code: 200,
		body: {
			data: data,
			offset: offset + length(data),
			size: size,
			running: running,
			exit: summary.exit,
			status: summary.status,
			title: summary.title,
			project: summary.project,
			format: summary.format
		}
	};
}

export function job_stop(job) {
	if (!match(job ?? '', JOB_RE))
		return err(400, 'Invalid job id');

	let dir = job_dir(job);

	if (!is_dir(dir))
		return err(404, 'Job not found');

	let summary = job_summary(job);

	if (!summary.running)
		return { code: 200, body: { job: job, stopped: false, status: summary.status } };

	let pid = read_pid(dir);

	if (!pid || pid <= 0 || !pid_alive(pid))
		return err(409, 'Job process is not running');

	let meta = read_json(`${dir}/meta.json`, {});
	let leader = proc_stat(pid);
	let pids = [ pid ];

	// Only trust the process group when the recorded PID is still the job
	// leader itself, so a recycled PID can never make us kill an unrelated
	// process group.
	if (meta.pgroup === true && leader && leader.pgrp == pid && is_job_process(pid))
		pids = group_pids(pid);

	// Signal every member with an explicit positive PID; `kill -- -PGID`
	// is parsed inconsistently by busybox and procps.
	signal_pids(pids, '-TERM');

	let deadline = time() + 3;

	while (time() < deadline) {
		if (!length(live_pids(pids)))
			break;

		sleep(200);
	}

	let survivors = live_pids(pids);
	let killed = false;

	if (length(survivors)) {
		signal_pids(survivors, '-KILL');
		killed = true;

		let kill_deadline = time() + 2;

		while (time() < kill_deadline && length(live_pids(survivors)))
			sleep(100);
	}

	try {
		fs.writefile(`${dir}/status`, 'stopping\n');
	}
	catch (e) {
	}

	let alive = length(live_pids(pids));

	return {
		code: alive ? 500 : 200,
		body: {
			job: job,
			stopped: !alive,
			killed: killed,
			message: alive ? 'Failed to stop the job process' : null
		}
	};
}

export function version_info() {
	let installed = !!(is_file(COMPOSE_PLUGIN) || is_file('/usr/bin/docker-compose'));
	let version = null;
	let engine_api = null;
	let jobs_supported = false;
	let models_supported = false;

	if (installed) {
		let result = run_capture(
			[ DOCKER_BIN, '-H', docker_host(), 'compose', 'version', '--format', 'json' ], 10);

		if (result.code == 0) {
			let data = json_from_output(result.output);

			if (type(data) == 'object')
				version = data.version ?? null;
		}

		let engine = run_capture(
			[ DOCKER_BIN, '-H', docker_host(), 'version', '--format', '{{.Server.APIVersion}}' ], 10);

		if (engine.code == 0) {
			engine_api = trim(engine.output);

			if (engine_api && match(engine_api, /^[0-9]+\.[0-9]+$/))
				jobs_supported = version_ge(engine_api, '1.57');
		}

		let model = run_capture([ DOCKER_BIN, '-H', docker_host(), 'model', 'version' ], 5);

		models_supported = (model.code == 0);
	}

	return {
		code: 200,
		body: {
			installed: installed,
			version: version,
			engine_api: engine_api,
			jobs_supported: jobs_supported,
			models_supported: models_supported,
			watch_supported: installed,
			publish_supported: installed,
			alpha_supported: installed
		}
	};
}

function create_job_dir() {
	mkdir_p(JOB_ROOT, 0o755);

	let base = `${time()}`;

	for (let i = 0; i < 50; i++) {
		let job = `${base}-${i}`;
		let dir = job_dir(job);
		let made = null;

		try { made = fs.mkdir(dir, 0o700); } catch (e) { made = null; }

		if (made && is_dir(dir))
			return { job: job, dir: dir };
	}

	return null;
}

function action_verb(action) {
	if (action == 'up') return 'Up';
	if (action == 'down') return 'Down';
	if (action == 'update') return 'Update';
	if (action == 'scale') return 'Scale';
	if (action == 'logs') return 'Logs';
	if (action == 'watch') return 'Watch';
	if (action == 'delete') return 'Delete';
	if (action == 'clone') return 'Clone';
	if (action == 'publish') return 'Publish';

	return action;
}

function launch_job(name, action, title, commands, format) {
	let conflict = active_job(name);

	if (conflict)
		return err(409, `Another Compose job is already running: ${conflict.id}`);

	if (!is_file(JOB_RUNNER))
		return err(500, 'Compose job runner is missing');

	if (!is_file(UCODE_BIN))
		return err(500, 'ucode interpreter is missing');

	mkdir_p(EMPTY_DIR, 0o755);

	let job = create_job_dir();

	if (!job)
		return err(500, 'Unable to create a job directory');

	let conf = settings();
	let created = time();
	let pgroup = (setsid_bin() != null);

	let plan = {
		project: name,
		action: action,
		title: title,
		created: created,
		format: format,
		log_max_bytes: conf.log_max_bytes,
		commands: commands
	};

	let meta = {
		project: name,
		action: action,
		title: title,
		created: created,
		format: format,
		pgroup: pgroup
	};

	try {
		fs.writefile(`${job.dir}/plan.json`, sprintf('%J', plan));
		fs.writefile(`${job.dir}/meta.json`, sprintf('%J', meta));
		fs.writefile(`${job.dir}/status`, 'starting\n');
	}
	catch (e) {
		rmrf(job.dir);
		return err(500, `Unable to prepare the job: ${e}`);
	}

	if (!is_file(`${job.dir}/plan.json`) || !is_file(`${job.dir}/meta.json`)) {
		rmrf(job.dir);
		return err(500, 'Unable to write the job files');
	}

	let shell = [ '/bin/sh', '-c',
		'jobdir="$1"; shift; echo $$ > "$jobdir/pid"; exec "$@"',
		'sh', job.dir, UCODE_BIN, JOB_RUNNER, job.dir ];

	let sid = setsid_bin();

	if (sid) {
		let wrapped = [ sid ];

		for (let arg in shell)
			push(wrapped, arg);

		shell = wrapped;
	}

	let launch = [ '/bin/sh', '-c',
		'jobdir="$1"; shift; exec "$@" >>"$jobdir/log" 2>&1 </dev/null &',
		'sh', job.dir ];

	for (let arg in shell)
		push(launch, arg);

	let result = system(launch);

	if (result != 0) {
		rmrf(job.dir);
		return err(500, 'Failed to launch the Compose job');
	}

	return {
		code: 200,
		body: {
			job: job.job,
			title: title,
			action: action,
			project: name
		}
	};
}

export function start_job(args) {
	args = (type(args) == 'object') ? args : {};

	let name = trim(args.project ?? '');
	let action = trim(args.action ?? '');

	if (!valid_project(name))
		return err(400, 'Invalid project name');

	if (index(JOB_ACTIONS, action) < 0)
		return err(501, 'This operation is not available yet');

	let resolved = resolve_project(name);

	if (resolved.error)
		return err(404, resolved.error);

	let project = resolved.project;
	let needs_file = (action == 'up' || action == 'update' || action == 'scale' ||
		action == 'logs' || action == 'watch' || action == 'publish');

	if (needs_file && (!project.dir || !project.main_file))
		return err(400, 'No Compose file found for this project');

	// Writing operations are only allowed inside the configured roots; the
	// UI already hides these buttons, enforce it again on the backend.
	if ((action == 'up' || action == 'update' || action == 'scale' ||
	     action == 'watch' || action == 'publish') &&
	    (project.external || project.writable === false))
		return err(403, 'Project directory is outside the configured Compose roots');

	let services = sanitize_services(args.services);

	if (services == null)
		return err(400, 'Invalid service name');

	let built = build_commands(project, action, args.options, services, false);

	if (built.error)
		return err(400, built.error);

	return launch_job(name, action, `${action_verb(action)} ${name}`, built.commands, built.format);
}

export function job_log_path(job) {
	if (!match(job ?? '', JOB_RE))
		return null;

	let path = `${job_dir(job)}/log`;

	return is_file(path) ? path : null;
}

export function project_file_path(project, file) {
	if (!valid_project(project) || !match(file ?? '', FILE_RE))
		return null;

	let resolved = resolve_project(project);

	if (resolved.error || !resolved.project.dir)
		return null;

	let conf = settings();

	if (!within_roots(resolved.project.dir, conf.roots))
		return null;

	let dir;

	try {
		dir = fs.realpath(resolved.project.dir);
	}
	catch (e) {
		return null;
	}

	let path = `${dir}/${file}`;
	let st = fs.lstat(path);

	if (!st || st.type != 'file')
		return null;

	let real;

	try {
		real = fs.realpath(path);
	}
	catch (e) {
		return null;
	}

	if (real != dir && substr(real, 0, length(dir) + 1) != dir + '/')
		return null;

	return real;
}

export function read_project_file(project, file) {
	let path = project_file_path(project, file);

	if (!path)
		return err(404, 'File not found');

	let st = stat_path(path);

	if (!st || st.size > MAX_FILE_BYTES)
		return err(413, 'File is too large to display');

	return {
		code: 200,
		body: {
			name: file,
			content: read_text(path) ?? '',
			size: st.size,
			mtime: int(st.mtime ?? 0)
		}
	};
}

// ---------------------------------------------------------------------------
// Stage 2: editing, backups, validation and project management
// ---------------------------------------------------------------------------

function writable_project(name) {
	let resolved = resolve_project(name);

	if (resolved.error || !resolved.project || !resolved.project.dir)
		return { error: err(404, resolved.error ?? 'Project not found') };

	let conf = settings();

	if (resolved.project.external || !within_roots(resolved.project.dir, conf.roots))
		return { error: err(403, 'Project directory is outside the configured Compose roots') };

	let dir;

	try {
		dir = fs.realpath(resolved.project.dir);
	}
	catch (e) {
		return { error: err(404, 'Project directory not found') };
	}

	return { dir: dir, project: resolved.project, conf: conf };
}

function path_in_project(dir, file) {
	if (type(file) != 'string' || !match(file, FILE_RE))
		return null;

	return `${dir}/${file}`;
}

function file_mode(file) {
	return (substr(file, 0, 4) == '.env') ? 0o600 : 0o644;
}

function backup_dir(project) {
	return `${BACKUP_ROOT}/${project}`;
}

function backup_list_raw(project) {
	let names = fs.lsdir(backup_dir(project));
	let list = [];

	if (type(names) != 'array')
		return list;

	for (let name in names) {
		let m = match(name, /^([0-9]{8,})-([0-9]+)-([A-Za-z0-9._-]+)$/);

		if (!m)
			continue;

		let st = fs.stat(`${backup_dir(project)}/${name}`);

		if (!st || st.type != 'file')
			continue;

		push(list, { name: name, time: int(m[1]), file: m[3], size: st.size });
	}

	sort(list, function(a, b) {
		if (a.time != b.time)
			return a.time > b.time;

		return a.name > b.name;
	});

	return list;
}

function prune_backups(project, keep) {
	let list = backup_list_raw(project);

	for (let i = keep; i < length(list); i++) {
		try { fs.unlink(`${backup_dir(project)}/${list[i].name}`); } catch (e) { }
	}
}

function create_backup(project, file) {
	let info = writable_project(project);

	if (info.error)
		return null;

	let path = path_in_project(info.dir, file);

	if (!path || !is_file(path))
		return null;

	let st = fs.stat(path);

	if (!st || st.size > MAX_EDIT_BYTES || st.type != 'file')
		return null;

	let content = read_text(path);

	if (content == null)
		return null;

	let dir = backup_dir(project);

	mkdir_p(dir, 0o700);

	let stamp = time();
	let seq = 0;
	let name;

	while (true) {
		name = `${stamp}-${seq++}-${file}`;

		if (!fs.lstat(`${dir}/${name}`))
			break;
	}

	if (!safe_write(`${dir}/${name}`, content, 0o600))
		return null;

	prune_backups(project, info.conf.backup_keep);

	return name;
}

function backup_path(project, backup) {
	if (!valid_project(project) || type(backup) != 'string')
		return null;

	let m = match(backup, /^([0-9]{8,})-([0-9]+)-([A-Za-z0-9._-]+)$/);

	if (!m)
		return null;

	let path = `${backup_dir(project)}/${backup}`;
	let st = fs.lstat(path);

	if (!st || st.type != 'file')
		return null;

	return { path: path, file: m[3], time: int(m[1]) };
}

export function file_read(args) {
	args = (type(args) == 'object') ? args : {};

	let project = args.project;
	let file = args.file;

	if (!valid_project(project))
		return err(400, 'Invalid project name');

	if (type(file) != 'string' || !match(file, FILE_RE))
		return err(400, 'Invalid file name');

	let info = writable_project(project);

	if (info.error)
		return info.error;

	let path = path_in_project(info.dir, file);
	let st = fs.lstat(path);

	if (!st)
		return {
			code: 200,
			body: { project: project, file: file, exists: false, content: '', size: 0, mtime: 0 }
		};

	if (st.type != 'file')
		return err(400, 'Not a regular file');

	if (st.size > MAX_EDIT_BYTES)
		return err(413, 'File is too large to edit');

	return {
		code: 200,
		body: {
			project: project,
			file: file,
			exists: true,
			content: read_text(path) ?? '',
			size: st.size,
			mtime: int(st.mtime ?? 0)
		}
	};
}

export function file_write(args) {
	args = (type(args) == 'object') ? args : {};

	let project = args.project;
	let file = args.file;
	let content = args.content;

	if (!valid_project(project))
		return err(400, 'Invalid project name');

	if (type(file) != 'string' || !match(file, FILE_RE))
		return err(400, 'Invalid file name');

	if (type(content) != 'string')
		return err(400, 'Invalid file content');

	if (length(content) > MAX_EDIT_BYTES)
		return err(413, 'File is too large to save');

	let info = writable_project(project);

	if (info.error)
		return info.error;

	let path = path_in_project(info.dir, file);
	let existed = is_file(path);
	let backup = null;

	if (existed) {
		backup = create_backup(project, file);

		if (!backup)
			return err(500, 'Unable to back up the current file');
	}

	if (!safe_write(path, content, file_mode(file)))
		return err(500, 'Unable to write the file');

	return {
		code: 200,
		body: {
			project: project,
			file: file,
			size: length(content),
			created: !existed,
			backup: backup
		}
	};
}

export function file_delete(args) {
	args = (type(args) == 'object') ? args : {};

	let project = args.project;
	let file = args.file;

	if (!valid_project(project))
		return err(400, 'Invalid project name');

	if (type(file) != 'string' || !match(file, FILE_RE))
		return err(400, 'Invalid file name');

	let info = writable_project(project);

	if (info.error)
		return info.error;

	let path = path_in_project(info.dir, file);

	if (!is_file(path))
		return err(404, 'File not found');

	let backup = create_backup(project, file);

	if (!backup)
		return err(500, 'Unable to back up the current file');

	try {
		let ok = fs.unlink(path);

		if (!ok)
			return err(500, 'Unable to delete the file');
	}
	catch (e) {
		return err(500, 'Unable to delete the file');
	}

	return { code: 200, body: { project: project, file: file, backup: backup } };
}

export function backup_list(args) {
	args = (type(args) == 'object') ? args : {};

	if (!valid_project(args.project))
		return err(400, 'Invalid project name');

	return {
		code: 200,
		body: {
			project: args.project,
			backups: backup_list_raw(args.project)
		}
	};
}

export function backup_read(args) {
	args = (type(args) == 'object') ? args : {};

	let bp = backup_path(args.project, args.backup);

	if (!bp)
		return err(404, 'Backup not found');

	let st = fs.stat(bp.path);

	if (!st || st.size > MAX_EDIT_BYTES)
		return err(413, 'Backup is too large to display');

	return {
		code: 200,
		body: {
			project: args.project,
			backup: args.backup,
			file: bp.file,
			time: bp.time,
			size: st.size,
			content: read_text(bp.path) ?? ''
		}
	};
}

export function backup_delete(args) {
	args = (type(args) == 'object') ? args : {};

	let bp = backup_path(args.project, args.backup);

	if (!bp)
		return err(404, 'Backup not found');

	try {
		let ok = fs.unlink(bp.path);

		if (!ok)
			return err(500, 'Unable to delete the backup');
	}
	catch (e) {
		return err(500, 'Unable to delete the backup');
	}

	return { code: 200, body: { project: args.project, backup: args.backup } };
}

export function backup_restore(args) {
	args = (type(args) == 'object') ? args : {};

	let bp = backup_path(args.project, args.backup);

	if (!bp)
		return err(404, 'Backup not found');

	let info = writable_project(args.project);

	if (info.error)
		return info.error;

	let content = read_text(bp.path);

	if (content == null)
		return err(404, 'Backup not found');

	let path = path_in_project(info.dir, bp.file);

	if (!path)
		return err(400, 'Invalid backup file name');

	let previous = null;

	if (is_file(path)) {
		previous = create_backup(args.project, bp.file);

		if (!previous)
			return err(500, 'Unable to back up the current file');
	}

	if (!safe_write(path, content, file_mode(bp.file)))
		return err(500, 'Unable to restore the backup');

	return {
		code: 200,
		body: {
			project: args.project,
			backup: args.backup,
			file: bp.file,
			restored: true,
			previous: previous
		}
	};
}

function diff_tool() {
	return find_bin([ '/usr/bin/diff', '/bin/diff' ]);
}

function fallback_diff(old, cur, file) {
	let a = split(old, '\n');
	let b = split(cur, '\n');
	let out = `--- a/${file}\n+++ b/${file}\n`;
	let n = max(length(a), length(b));
	let changes = 0;

	for (let i = 0; i < n; i++) {
		let x = a[i] ?? null;
		let y = b[i] ?? null;

		if (x == y)
			continue;

		changes++;

		if (changes <= 2000) {
			out += `@@ line ${i + 1} @@\n`;

			if (x != null)
				out += `-${x}\n`;

			if (y != null)
				out += `+${y}\n`;
		}
	}

	if (changes > 2000)
		out += `... (${changes - 2000} more changed lines)\n`;

	if (changes == 0)
		out += '(no changes)\n';

	return out;
}

export function backup_diff(args) {
	args = (type(args) == 'object') ? args : {};

	let bp = backup_path(args.project, args.backup);

	if (!bp)
		return err(404, 'Backup not found');

	let info = writable_project(args.project);

	if (info.error)
		return info.error;

	let current = path_in_project(info.dir, bp.file);

	if (!current)
		return err(400, 'Invalid backup file name');

	let old = read_text(bp.path) ?? '';
	let cur = is_file(current) ? (read_text(current) ?? '') : '';
	let tool = diff_tool();
	let diff = null;

	if (tool && is_file(current)) {
		let result = run_capture([ tool, '-u', bp.path, current ], 15);

		if (result.code == 0 || result.code == 1) {
			diff = result.output;
			diff = replace(diff, bp.path, `a/${bp.file}`);
			diff = replace(diff, current, `b/${bp.file}`);
		}
	}

	if (diff == null)
		diff = fallback_diff(old, cur, bp.file);

	if (length(diff) > MAX_DIFF_BYTES)
		diff = substr(diff, 0, MAX_DIFF_BYTES) + '\n... (diff truncated)\n';

	return {
		code: 200,
		body: {
			project: args.project,
			backup: args.backup,
			file: bp.file,
			time: bp.time,
			diff: diff
		}
	};
}

// Hide .env values from error text that is sent back to the browser
function redact_env(text, dir) {
	if (!text || !dir)
		return text;

	for (let line in split(read_text(`${dir}/.env`) ?? '', '\n')) {
		let m = match(trim(line), /^[^#=]+=(.*)$/);

		if (!m)
			continue;

		let v = trim(m[1]);
		let q = match(v, /^"(.*)"$/) || match(v, /^'(.*)'$/);

		if (q)
			v = q[1];

		if (length(v) >= 4)
			text = join('***', split(text, v));
	}

	return text;
}

function mask_config(node) {
	if (type(node) == 'array') {
		for (let i = 0; i < length(node); i++)
			node[i] = mask_config(node[i]);

		return node;
	}

	if (type(node) != 'object')
		return node;

	for (let key, value in node) {
		if (key == 'environment' || key == 'args') {
			if (type(value) == 'object') {
				for (let name in value)
					value[name] = '********';

				node[key] = value;
				continue;
			}

			if (type(value) == 'array') {
				let masked = [];

				for (let entry in value) {
					if (type(entry) != 'string') {
						push(masked, '********');
						continue;
					}

					let idx = index(entry, '=');

					push(masked, (idx > 0) ? substr(entry, 0, idx + 1) + '********' : '********');
				}

				node[key] = masked;
				continue;
			}
		}

		node[key] = mask_config(value);
	}

	return node;
}

export function config_check(args) {
	args = (type(args) == 'object') ? args : {};

	let project = args.project;

	if (!valid_project(project))
		return err(400, 'Invalid project name');

	let info = writable_project(project);

	if (info.error)
		return info.error;

	if (!info.project.main_file)
		return err(400, 'No Compose file found for this project');

	let file_error = compose_file_error(info.project);

	if (file_error)
		return err(400, file_error);

	let profiles = parse_profiles(args.profiles);

	if (profiles == null)
		return err(400, 'Invalid profile name');

	let argv = base_command(info.project, false, false, { profiles: profiles });

	push(argv, 'config', '--format', 'json');

	let result = run_capture_split(argv, 20);
	let output = redact_env(trim(result.error || result.output), info.project.dir);

	if (result.code != 0) {
		let m = match(output, /line ([0-9]+)/);
		let fm = match(output, /validating ([^:\n]+\.ya?ml)/);

		return {
			code: 200,
			body: {
				ok: false,
				file: fm ? basename(fm[1]) : info.project.main_file,
				line: m ? int(m[1]) : null,
				error: output || 'Compose validation failed'
			}
		};
	}

	let config = json_from_output(result.output);

	if (type(config) != 'object')
		return { code: 200, body: { ok: false, error: 'Unable to parse the Compose configuration output' } };

	return {
		code: 200,
		body: {
			ok: true,
			config: mask_config(config),
			warning: redact_env(trim(result.error), info.project.dir) || null
		}
	};
}

export function project_create(args) {
	args = (type(args) == 'object') ? args : {};

	let name = trim(args.name ?? '');

	if (!valid_project(name))
		return err(400, 'Invalid project name (use lowercase letters, digits, "-" and "_")');

	let conf = settings();
	let root = conf.roots[0];

	if (!is_dir(root)) {
		mkdir_p(root, 0o755);

		if (!is_dir(root))
			return err(500, 'Unable to create the project root');
	}

	let dir = `${root}/${name}`;

	if (fs.lstat(dir))
		return err(409, 'Project directory already exists');

	try {
		fs.mkdir(dir, 0o755);
	}
	catch (e) {
		return err(500, `Unable to create the project directory: ${e}`);
	}

	if (!is_dir(dir))
		return err(500, 'Unable to create the project directory');

	let content = (type(args.content) == 'string' && args.content != '') ? args.content : DEFAULT_COMPOSE;

	if (length(content) > MAX_EDIT_BYTES) {
		rmrf(dir);
		return err(413, 'Compose file is too large');
	}

	if (!safe_write(`${dir}/compose.yaml`, content, 0o644)) {
		rmrf(dir);
		return err(500, 'Unable to write the Compose file');
	}

	let env = args.env;

	if (type(env) == 'string' && env != '' && !safe_write(`${dir}/.env`, env, 0o600)) {
		rmrf(dir);
		return err(500, 'Unable to write the environment file');
	}

	return { code: 200, body: { project: name, dir: dir } };
}

function copy_tree(src, dst, state) {
	let names = fs.lsdir(src);

	if (type(names) != 'array') {
		state.error = `Unable to read directory: ${basename(src)}`;
		return;
	}

	for (let name in names) {
		if (state.files >= MAX_COPY_FILES || state.bytes >= MAX_COPY_BYTES) {
			state.error = 'The project is too large to copy (file count or total size limit)';
			return;
		}

		if (name == '.git' || name == 'node_modules' || name == '.dockerman' || name == 'lost+found')
			continue;

		let sp = `${src}/${name}`;
		let dp = `${dst}/${name}`;
		let st = fs.lstat(sp);

		if (!st)
			continue;

		if (st.type == 'directory') {
			if (!is_dir(dp)) {
				try { fs.mkdir(dp, 0o755); } catch (e) { }

				if (!is_dir(dp)) {
					state.error = `Unable to create directory: ${name}`;
					return;
				}
			}

			if (st.mode)
				try { fs.chmod(dp, st.mode & 0o777); } catch (e) { }

			copy_tree(sp, dp, state);

			if (state.error)
				return;
		}
		else if (st.type == 'file') {
			if (st.size > MAX_COPY_FILE_SIZE) {
				state.error = `File is too large to copy: ${name}`;
				return;
			}

			let content = read_text(sp);

			if (content == null) {
				state.error = `Unable to read file: ${name}`;
				return;
			}

			let mode = st.mode ? (st.mode & 0o777) : file_mode(name);

			if (!safe_write(dp, content, mode)) {
				state.error = `Unable to write file: ${name}`;
				return;
			}

			state.files++;
			state.bytes += st.size;
		}
	}
}

export function project_import(args) {
	args = (type(args) == 'object') ? args : {};

	let source = trim(args.path ?? '');
	let mode = trim(args.mode ?? 'copy');

	if (mode != 'copy' && mode != 'adopt')
		return err(400, 'Unsupported import mode');

	if (substr(source, 0, 1) != '/')
		return err(400, 'An absolute source path is required');

	let src;

	try {
		src = fs.realpath(source);
	}
	catch (e) {
		return err(404, 'Source directory not found');
	}

	if (!is_dir(src))
		return err(400, 'Source path is not a directory');

	let main = null;

	for (let candidate in COMPOSE_FILE_NAMES) {
		if (is_file(`${src}/${candidate}`)) {
			main = candidate;
			break;
		}
	}

	if (!main)
		return err(400, 'No Compose file found in the source directory');

	let meta = read_metadata(src);
	let derived = valid_project(meta.name) ? meta.name
		: (name_from_compose_file(`${src}/${main}`) || normalize_name(basename(src)));
	let requested = trim(args.name ?? '');
	let name = requested || derived;

	if (!valid_project(name))
		return err(400, 'Invalid project name');

	let conf = settings();

	// Adopt the directory in place: add it as a managed root instead of
	// copying (and potentially losing) its Dockerfile, configuration or data.
	if (mode == 'adopt') {
		if (within_roots(src, conf.roots))
			return err(409, 'The source directory is already inside a configured project root');

		if (requested != '' && name != derived)
			return err(400, 'Adopted projects keep their existing name');

		if (!resolve_project(name).error)
			return err(409, 'A project with this name already exists');

		let roots = [];

		for (let root in conf.roots)
			push(roots, root);

		push(roots, src);

		let saved = settings_set({ roots: roots });

		if (saved.code != 200)
			return saved;

		return { code: 200, body: { project: name, dir: src, adopted: true } };
	}

	let root = conf.roots[0];

	if (!is_dir(root)) {
		mkdir_p(root, 0o755);

		if (!is_dir(root))
			return err(500, 'Unable to create the project root');
	}

	let dst = `${root}/${name}`;

	if (fs.lstat(dst))
		return err(409, 'Project directory already exists');

	try {
		fs.mkdir(dst, 0o755);
	}
	catch (e) {
		return err(500, `Unable to create the project directory: ${e}`);
	}

	if (!is_dir(dst))
		return err(500, 'Unable to create the project directory');

	let state = { files: 0, bytes: 0 };

	copy_tree(src, dst, state);

	if (state.error) {
		rmrf(dst);
		return err(413, state.error);
	}

	let main_dst = null;

	for (let candidate in COMPOSE_FILE_NAMES) {
		if (is_file(`${dst}/${candidate}`)) {
			main_dst = candidate;
			break;
		}
	}

	if (!main_dst) {
		rmrf(dst);
		return err(400, 'No Compose file could be imported');
	}

	if (!rewrite_project_names({ dir: dst, main_file: main_dst, config_files: [] }, name)) {
		rmrf(dst);
		return err(500, 'Unable to update the Compose project name');
	}

	return {
		code: 200,
		body: { project: name, dir: dst, files: state.files, bytes: state.bytes }
	};
}

function schedule_migrate(old_name, new_name) {
	let ctx = cursor();

	try {
		ctx.load(CONFIG);

		let old_sid = null;
		let new_sid = null;

		ctx.foreach(CONFIG, 'compose_update', function(sid) {
			let project = ctx.get(CONFIG, sid, 'project');

			if (project == old_name)
				old_sid = sid;

			if (project == new_name)
				new_sid = sid;
		});

		if (old_sid) {
			if (new_sid && new_sid != old_sid) {
				ctx.delete(CONFIG, old_sid);
			}
			else {
				ctx.set(CONFIG, old_sid, 'project', new_name);
			}

			ctx.commit(CONFIG);
		}
	}
	catch (e) {
	}

	try { ctx.unload(); } catch (e) { }
}

export function project_rename(args) {
	args = (type(args) == 'object') ? args : {};

	let project = args.project;
	let name = trim(args.name ?? '');

	if (!valid_project(project) || !valid_project(name))
		return err(400, 'Invalid project name');

	if (project == name)
		return err(400, 'The new name is the same as the current name');

	let info = writable_project(project);

	if (info.error)
		return info.error;

	let parent = dirname(info.dir);

	if (!within_roots(parent, info.conf.roots))
		return err(403, 'The project root itself cannot be renamed');

	let containers = run_capture([
		DOCKER_BIN, '-H', docker_host(), 'ps', '-aq',
		'--filter', `label=com.docker.compose.project=${project}`
	], 10);

	if (containers.code == 0 && trim(containers.output) != '')
		return err(409, 'Stop and remove the containers of this project before renaming it');

	let file_error = compose_file_error(info.project);

	if (file_error)
		return err(400, file_error);

	let source_files = compose_files(info.project);
	let dst = `${parent}/${name}`;

	if (fs.lstat(dst))
		return err(409, 'Project directory already exists');

	try {
		if (!fs.rename(info.dir, dst))
			return err(500, 'Unable to rename the project');
	}
	catch (e) {
		return err(500, `Unable to rename the project: ${e}`);
	}

	let dst_project = { dir: dst, main_file: info.project.main_file, config_files: [] };

	for (let file in source_files)
		push(dst_project.config_files, `${dst}/${basename(file)}`);

	if (!rewrite_project_names(dst_project, name)) {
		try { fs.rename(dst, info.dir); } catch (e) { }

		return err(500, 'Unable to update the Compose project name');
	}

	let meta_path = `${dst}/.dockerman/project.json`;

	if (is_file(meta_path)) {
		let meta = read_json(meta_path, {});

		if (type(meta) == 'object') {
			meta.name = name;

			try { fs.writefile(meta_path, sprintf('%J', meta)); } catch (e) { }
		}
	}

	if (is_dir(backup_dir(project)) && !fs.lstat(backup_dir(name))) {
		try { fs.rename(backup_dir(project), backup_dir(name)); } catch (e) { }
	}

	schedule_migrate(project, name);

	return { code: 200, body: { project: name, previous: project, dir: dst } };
}

export function project_clone(args) {
	args = (type(args) == 'object') ? args : {};

	let project = args.project;
	let name = trim(args.name ?? '');

	if (!valid_project(project) || !valid_project(name))
		return err(400, 'Invalid project name');

	let info = writable_project(project);

	if (info.error)
		return info.error;

	let parent = dirname(info.dir);

	if (!within_roots(parent, info.conf.roots))
		parent = info.conf.roots[0];

	let dst = `${parent}/${name}`;

	if (fs.lstat(dst))
		return err(409, 'Project directory already exists');

	if (!is_dir(parent))
		mkdir_p(parent, 0o755);

	try {
		fs.mkdir(dst, 0o755);
	}
	catch (e) {
		return err(500, `Unable to create the project directory: ${e}`);
	}

	if (!is_dir(dst))
		return err(500, 'Unable to create the project directory');

	let state = { files: 0, bytes: 0 };

	copy_tree(info.dir, dst, state);

	if (state.error) {
		rmrf(dst);
		return err(413, state.error);
	}

	let dst_files = [];

	for (let file in compose_files(info.project))
		push(dst_files, `${dst}/${basename(file)}`);

	if (!length(dst_files)) {
		for (let candidate in COMPOSE_FILE_NAMES) {
			if (is_file(`${dst}/${candidate}`)) {
				push(dst_files, `${dst}/${candidate}`);
				break;
			}
		}
	}

	let main = null;

	for (let file in dst_files) {
		if (is_file(file)) {
			main = basename(file);
			break;
		}
	}

	if (!main) {
		rmrf(dst);
		return err(500, 'The cloned project does not contain a Compose file');
	}

	if (!rewrite_project_names({ dir: dst, main_file: main, config_files: dst_files }, name)) {
		rmrf(dst);
		return err(500, 'Unable to update the Compose project name');
	}

	return {
		code: 200,
		body: {
			project: name,
			previous: project,
			dir: dst,
			files: state.files,
			bytes: state.bytes
		}
	};
}

function shell_split(text) {
	let args = [];
	let cur = '';
	let quote = null;
	let escaped = false;
	let started = false;

	for (let i = 0; i < length(text); i++) {
		let ch = substr(text, i, 1);

		if (escaped) {
			cur += ch;
			escaped = false;
			continue;
		}

		if (quote == "'") {
			if (ch == "'")
				quote = null;
			else
				cur += ch;

			continue;
		}

		if (quote == '"') {
			if (ch == '"')
				quote = null;
			else if (ch == '\\')
				escaped = true;
			else
				cur += ch;

			continue;
		}

		if (ch == '\\') {
			escaped = true;
			started = true;
			continue;
		}

		if (ch == "'" || ch == '"') {
			quote = ch;
			started = true;
			continue;
		}

		if (ch == ' ' || ch == '\t' || ch == '\n') {
			if (started) {
				push(args, cur);
				cur = '';
				started = false;
			}

			continue;
		}

		cur += ch;
		started = true;
	}

	if (quote != null)
		return null;

	if (escaped)
		cur += '\\';

	if (started)
		push(args, cur);

	return args;
}

function yaml_quote(value) {
	let text = `${value}`;

	text = replace(text, /\\/g, '\\\\');
	text = replace(text, /"/g, '\\"');

	return `"${text}"`;
}

function service_name_from(image) {
	let name = basename(image ?? '');
	let idx = index(name, ':');

	if (idx >= 0)
		name = substr(name, 0, idx);

	name = replace(lc(name), /[^a-z0-9_.-]+/g, '-');
	name = replace(name, /^[^a-z0-9]+/, '');

	if (length(name) > 63)
		name = substr(name, 0, 63);

	return name || 'app';
}

export function run_convert(args) {
	args = (type(args) == 'object') ? args : {};

	let command = trim(args.command ?? '');

	if (command == '')
		return err(400, 'A docker run command is required');

	let argv = shell_split(command);

	if (!argv || length(argv) < 3)
		return err(400, 'Unable to parse the docker run command');

	let pos = 0;

	if (basename(argv[0]) == 'docker' || basename(argv[0]) == 'podman')
		pos = 1;

	if (argv[pos] != 'run')
		return err(400, 'Only docker run commands are supported');

	pos++;

	let opts = {
		ports: [], volumes: [], env: [], labels: [], devices: [], tmpfs: [],
		cap_add: [], cap_drop: []
	};
	let warnings = [];
	let name = null;
	let restart = null;
	let network = null;
	let hostname = null;
	let user = null;
	let workdir = null;
	let entrypoint = null;
	let privileged = false;
	let image = null;
	let rest = [];

	while (pos < length(argv)) {
		let arg = argv[pos];

		if (substr(arg, 0, 1) != '-' || arg == '-') {
			image = arg;
			pos++;
			break;
		}

		let key = arg;
		let value = null;
		let eq = index(arg, '=');

		if (eq > 0) {
			key = substr(arg, 0, eq);
			value = substr(arg, eq + 1);
		}
		else if (match(key, /^-(p|v|e|u|w|l|h).+/)) {
			value = substr(key, 2);
			key = substr(key, 0, 2);
		}

		if (value == null && index([
			'-p', '-v', '-e', '-u', '-w', '-l', '-h',
			'--name', '--publish', '--volume', '--env', '--restart', '--network',
			'--hostname', '--entrypoint', '--user', '--workdir', '--label',
			'--cap-add', '--cap-drop', '--device', '--tmpfs', '--mount', '--env-file',
			'--memory', '--memory-swap', '--cpus', '--cpu-shares', '--ulimit',
			'--health-cmd', '--health-interval', '--health-retries', '--health-timeout',
			'--log-driver', '--log-opt', '--dns', '--dns-search', '--add-host',
			'--security-opt', '--platform', '--pull', '--gpus', '--ip', '--ip6',
			'--mac-address', '--expose', '--link', '--pid', '--ipc', '--uts',
			'--userns', '--cgroup-parent', '--stop-signal', '--stop-timeout'
		], key) >= 0) {
			pos++;

			if (pos >= length(argv))
				return err(400, `Missing value for ${key}`);

			value = argv[pos];
		}

		switch (key) {
		case '--name':
			name = value;
			break;
		case '-p':
		case '--publish':
			push(opts.ports, value);
			break;
		case '-v':
		case '--volume':
			push(opts.volumes, value);
			break;
		case '-e':
		case '--env':
			push(opts.env, value);
			break;
		case '--restart':
			restart = value;
			break;
		case '--network':
			network = value;
			break;
		case '-h':
		case '--hostname':
			hostname = value;
			break;
		case '-u':
		case '--user':
			user = value;
			break;
		case '-w':
		case '--workdir':
			workdir = value;
			break;
		case '--entrypoint':
			entrypoint = value;
			break;
		case '-l':
		case '--label':
			push(opts.labels, value);
			break;
		case '--cap-add':
			push(opts.cap_add, value);
			break;
		case '--cap-drop':
			push(opts.cap_drop, value);
			break;
		case '--device':
			push(opts.devices, value);
			break;
		case '--tmpfs':
			push(opts.tmpfs, value);
			break;
		case '--mount': {
			let mount = match(value, /^(?:type=bind,)?(?:source|src)=([^,]+),(?:target|destination|dst)=([^,]+)(,readonly|,ro)?/);

			if (mount)
				push(opts.volumes, `${mount[1]}:${mount[2]}${mount[3] ? ':ro' : ''}`);
			else
				push(warnings, `Unsupported --mount value: ${value}`);

			break;
		}
		case '--env-file':
			push(warnings, '--env-file is not imported; add the variables to .env instead');
			break;
		case '--privileged':
			privileged = true;
			break;
		case '-d':
		case '--detach':
		case '-i':
		case '-t':
		case '-it':
		case '--rm':
		case '--init':
			break;
		default:
			push(warnings, `Ignored option: ${key}`);
			break;
		}

		pos++;
	}

	if (!image)
		return err(400, 'No image specified in the docker run command');

	for (let i = pos; i < length(argv); i++)
		push(rest, argv[i]);

	let service = service_name_from(name || image);

	if (length(service) > 63)
		service = substr(service, 0, 63);

	if (!match(service, SERVICE_RE))
		service = 'app';

	let lines = [ 'services:', `  ${service}:` ];

	const add = function(line) { push(lines, `    ${line}`); };
	const add_list = function(key, values) {
		if (!length(values))
			return;

		push(lines, `    ${key}:`);

		for (let value in values)
			push(lines, `      - ${yaml_quote(value)}`);
	};

	add(`image: ${yaml_quote(image)}`);

	if (restart)
		add(`restart: ${yaml_quote(restart)}`);

	if (hostname)
		add(`hostname: ${yaml_quote(hostname)}`);

	if (user)
		add(`user: ${yaml_quote(user)}`);

	if (workdir)
		add(`workdir: ${yaml_quote(workdir)}`);

	if (network)
		add(`network_mode: ${yaml_quote(network)}`);

	if (privileged)
		add('privileged: true');

	add_list('ports', opts.ports);
	add_list('volumes', opts.volumes);
	add_list('environment', opts.env);
	add_list('labels', opts.labels);
	add_list('cap_add', opts.cap_add);
	add_list('cap_drop', opts.cap_drop);
	add_list('devices', opts.devices);
	add_list('tmpfs', opts.tmpfs);

	if (entrypoint)
		add(`entrypoint: ${yaml_quote(entrypoint)}`);

	if (length(rest)) {
		let quoted = [];

		for (let value in rest)
			push(quoted, yaml_quote(value));

		add(`command: [ ${join(', ', quoted)} ]`);
	}

	let yaml = join('\n', lines) + '\n';

	return {
		code: 200,
		body: {
			yaml: yaml,
			service: service,
			name: normalize_name(name || service),
			warnings: warnings
		}
	};
}

// ---------------------------------------------------------------------------
// Stage 3: services, status, service actions, deletion
// ---------------------------------------------------------------------------

function docker_ps(filters) {
	let argv = [ DOCKER_BIN, '-H', docker_host(), 'ps', '-a', '--format', 'json' ];

	for (let filter in filters)
		push(argv, '--filter', filter);

	let result = run_capture_split(argv, 20);
	let containers = [];
	let lines = split(trim(result.output), '\n');

	for (let line in lines) {
		line = trim(line);

		if (line == '')
			continue;

		try {
			let entry = json(line);

			if (type(entry) == 'object')
				push(containers, entry);
		}
		catch (e) {
		}
	}

	return {
		ok: (result.code == 0),
		error: trim(result.error) || trim(result.output),
		containers: containers
	};
}

function label_map(value) {
	if (type(value) == 'object')
		return value;

	let labels = {};

	if (type(value) != 'string')
		return labels;

	for (let pair in split(value, ',')) {
		let idx = index(pair, '=');

		if (idx > 0)
			labels[substr(pair, 0, idx)] = substr(pair, idx + 1);
	}

	return labels;
}

function container_summary(entry) {
	let labels = label_map(entry.Labels);
	let status = `${entry.Status ?? ''}`;
	let health = null;
	let m = match(status, /\((healthy|unhealthy|health: starting)\)/);

	if (m)
		health = m[1];

	let names = split(`${entry.Names ?? ''}`, ',');
	let name = trim(names[0] ?? '');

	return {
		id: `${entry.ID ?? ''}`,
		name: name,
		image: `${entry.Image ?? ''}`,
		state: lc(`${entry.State ?? ''}`),
		status: status,
		health: health,
		ports: `${entry.Ports ?? ''}`,
		created: `${entry.CreatedAt ?? ''}`,
		running_for: `${entry.RunningFor ?? ''}`,
		service: labels['com.docker.compose.service'] ?? ''
	};
}

export function project_services(args) {
	args = (type(args) == 'object') ? args : {};

	let name = trim(args.project ?? '');

	if (!valid_project(name))
		return err(400, 'Invalid project name');

	let resolved = resolve_project(name);

	if (resolved.error)
		return err(404, resolved.error);

	let project = resolved.project;
	let file_error = compose_file_error(project);

	if (file_error)
		return err(400, file_error);

	let map = {};
	let ps = docker_ps([ `label=com.docker.compose.project=${name}` ]);

	for (let entry in ps.containers) {
		let info = container_summary(entry);

		if (info.service == '')
			continue;

		if (!(info.service in map))
			map[info.service] = { name: info.service, containers: [], running: 0, total: 0, health: null };

		let service = map[info.service];

		push(service.containers, info);
		service.total++;

		if (info.state == 'running' || info.state == 'restarting' || info.state == 'paused')
			service.running++;

		if (info.health == 'unhealthy')
			service.health = 'unhealthy';
		else if (info.health && service.health == null)
			service.health = info.health;
	}

	let declared = [];
	let declared_index = {};

	if (project.dir && project.main_file) {
		let argv = base_command(project, false, false, {});

		push(argv, 'config', '--services');

		let result = run_capture_split(argv, 20);

		if (result.code == 0) {
			for (let line in split(trim(result.output), '\n')) {
				line = trim(line);

				if (line != '' && !(line in declared_index)) {
					declared_index[line] = true;
					push(declared, line);
				}
			}
		}
	}

	for (let service in declared) {
		if (!(service in map))
			map[service] = { name: service, containers: [], running: 0, total: 0, health: null };
	}

	let services = [];

	for (let service, info in map) {
		info.declared = (length(declared) == 0) ? true : (service in declared_index);
		push(services, info);
	}

	sort(services, function(a, b) {
		return (a.name < b.name) ? -1 : ((a.name > b.name) ? 1 : 0);
	});

	return {
		code: 200,
		body: {
			project: name,
			services: services,
			daemon_ok: ps.ok,
			error: ps.ok ? null : ps.error
		}
	};
}

function docker_stats(ids) {
	let stats = {};

	if (!length(ids))
		return stats;

	let argv = [ DOCKER_BIN, '-H', docker_host(), 'stats', '--no-stream', '--format', 'json' ];

	for (let id in ids)
		push(argv, id);

	let result = run_capture_split(argv, 20);

	for (let line in split(trim(result.output), '\n')) {
		line = trim(line);

		if (line == '')
			continue;

		try {
			let entry = json(line);

			if (type(entry) == 'object' && entry.ID)
				stats[entry.ID] = entry;
		}
		catch (e) {
		}
	}

	return stats;
}

function compose_profiles(project) {
	let profiles = [];

	if (!project || !project.dir || !project.main_file)
		return profiles;

	if (compose_file_error(project))
		return profiles;

	let argv = base_command(project, false, false, {});

	push(argv, 'config', '--profiles');

	let result = run_capture_split(argv, 20);

	if (result.code != 0)
		return profiles;

	for (let line in split(trim(result.output), '\n')) {
		line = trim(line);

		if (line != '' && index(profiles, line) < 0)
			push(profiles, line);
	}

	return profiles;
}

export function project_detail(args) {
	let services = project_services(args);

	if (services.code != 200)
		return services;

	let name = services.body.project;
	let resolved = resolve_project(name);
	let resources = { volumes: [], networks: [], secrets: [], configs: [] };
	let ids = [];

	for (let service in services.body.services) {
		for (let container in service.containers) {
			if (container.state == 'running' || container.state == 'paused')
				push(ids, container.id);
		}
	}

	let stats = docker_stats(ids);

	for (let service in services.body.services) {
		for (let container in service.containers) {
			for (let key, entry in stats) {
				if (key == container.id || index(container.id, key) == 0 || entry.Name == container.name) {
					container.stats = {
						cpu: entry.CPUPerc ?? '',
						memory: entry.MemUsage ?? '',
						memory_percent: entry.MemPerc ?? '',
						net: entry.NetIO ?? '',
						block: entry.BlockIO ?? ''
					};
					break;
				}
			}
		}
	}

	if (resolved.project && resolved.project.dir && resolved.project.main_file) {
		let conf = config_check({ project: name });

		if (conf.code == 200 && conf.body.ok && type(conf.body.config) == 'object') {
			let config = conf.body.config;

			resources.volumes = keys(config.volumes ?? {});
			resources.networks = keys(config.networks ?? {});
			resources.secrets = keys(config.secrets ?? {});
			resources.configs = keys(config.configs ?? {});
		}
	}

	return {
		code: 200,
		body: {
			project: name,
			services: services.body.services,
			resources: resources,
			profiles: compose_profiles(resolved.project),
			daemon_ok: services.body.daemon_ok,
			error: services.body.error
		}
	};
}

export function service_action(args) {
	args = (type(args) == 'object') ? args : {};

	let name = trim(args.project ?? '');
	let service = trim(args.service ?? '');
	let action = trim(args.action ?? '');

	if (!valid_project(name))
		return err(400, 'Invalid project name');

	if (!match(service, SERVICE_RE))
		return err(400, 'Invalid service name');

	if (index(ACTIONS, action) < 0)
		return err(400, 'Unsupported service action');

	let resolved = resolve_project(name);

	if (resolved.error)
		return err(404, resolved.error);

	let project = resolved.project;
	let profiles = parse_profiles(args.profiles);

	if (profiles == null)
		return err(400, 'Invalid profile name');

	let argv;

	if (project.dir && project.main_file) {
		let file_error = compose_file_error(project);

		if (file_error)
			return err(400, file_error);

		argv = base_command(project, false, false, { profiles: profiles });
		push(argv, action, service);
	}
	else {
		let ps = docker_ps([
			`label=com.docker.compose.project=${name}`,
			`label=com.docker.compose.service=${service}`
		]);

		if (!ps.ok)
			return err(502, ps.error || 'Unable to list the containers of this service');

		if (!length(ps.containers))
			return err(404, 'No containers found for this service');

		argv = [ DOCKER_BIN, '-H', docker_host(), action ];

		for (let entry in ps.containers)
			push(argv, `${entry.ID ?? ''}`);
	}

	let result = run_capture(argv, 30);

	return {
		code: (result.code == 0) ? 200 : 500,
		body: {
			project: name,
			service: service,
			action: action,
			output: trim(result.output),
			exit: result.code
		}
	};
}

export function project_delete(args) {
	args = (type(args) == 'object') ? args : {};

	let name = trim(args.project ?? '');

	if (!valid_project(name))
		return err(400, 'Invalid project name');

	let info = writable_project(name);

	if (info.error)
		return info.error;

	let file_error = compose_file_error(info.project);

	if (file_error)
		return err(400, file_error);

	let keep_files = (args.keep_files === true);
	let profiles = parse_profiles(args.profiles);

	if (profiles == null)
		return err(400, 'Invalid profile name');

	if (!keep_files) {
		let parent = dirname(info.dir);

		if (!within_roots(parent, info.conf.roots))
			return err(403, 'The project root itself cannot be deleted');
	}

	let ps = docker_ps([ `label=com.docker.compose.project=${name}` ]);
	let commands = [];

	if (info.project.main_file || length(ps.containers)) {
		let options = {
			remove_orphans: true,
			volumes: (args.remove_volumes === true),
			images: (args.remove_images === true) ? 'local' : null,
			profiles: profiles
		};
		let down = build_down_command(info.project, options, [], false);

		if (!down)
			return err(400, 'Invalid delete options');

		push(commands, down);
	}

	if (!keep_files) {
		push(commands, [ '/bin/rm', '-rf', info.dir ]);
	}
	else if (!length(commands)) {
		return err(400, 'Nothing to stop for this project');
	}

	return launch_job(name, 'delete',
		keep_files ? `Stop ${name}` : `Delete ${name}`, commands, 'progress');
}

// ---------------------------------------------------------------------------
// Stage 4: templates, URL/Git import, schedules, alpha generate
// ---------------------------------------------------------------------------

const PROJECT_TEMPLATES = [
	{
		id: 'blank',
		title: 'Blank',
		description: 'A single nginx service with no published ports.',
		compose: DEFAULT_COMPOSE,
		env: ''
	},
	{
		id: 'nginx',
		title: 'Nginx',
		description: 'Nginx on port 8080.',
		compose: 'services:\n  web:\n    image: nginx:alpine\n    restart: unless-stopped\n    ports:\n      - "8080:80"\n',
		env: ''
	},
	{
		id: 'postgres',
		title: 'PostgreSQL',
		description: 'PostgreSQL 16 with a persistent volume. Set the password in .env.',
		compose: 'services:\n  db:\n    image: postgres:16-alpine\n    restart: unless-stopped\n    environment:\n      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}\n    volumes:\n      - db-data:/var/lib/postgresql/data\n\nvolumes:\n  db-data:\n',
		env: 'POSTGRES_PASSWORD=change-me\n'
	},
	{
		id: 'redis',
		title: 'Redis',
		description: 'Redis 7 with a persistent volume.',
		compose: 'services:\n  cache:\n    image: redis:7-alpine\n    restart: unless-stopped\n    volumes:\n      - redis-data:/data\n\nvolumes:\n  redis-data:\n',
		env: ''
	},
	{
		id: 'wordpress',
		title: 'WordPress',
		description: 'WordPress with MariaDB on port 8080. Set the passwords in .env.',
		compose: 'services:\n  wordpress:\n    image: wordpress:latest\n    restart: unless-stopped\n    ports:\n      - "8080:80"\n    environment:\n      WORDPRESS_DB_HOST: db\n      WORDPRESS_DB_USER: wordpress\n      WORDPRESS_DB_PASSWORD: ${DB_PASSWORD}\n      WORDPRESS_DB_NAME: wordpress\n    volumes:\n      - wp-data:/var/www/html\n  db:\n    image: mariadb:11\n    restart: unless-stopped\n    environment:\n      MARIADB_ROOT_PASSWORD: ${DB_ROOT_PASSWORD}\n      MARIADB_DATABASE: wordpress\n      MARIADB_USER: wordpress\n      MARIADB_PASSWORD: ${DB_PASSWORD}\n    volumes:\n      - db-data:/var/lib/mysql\n\nvolumes:\n  wp-data:\n  db-data:\n',
		env: 'DB_PASSWORD=change-me\nDB_ROOT_PASSWORD=change-me-too\n'
	}
];

export function templates() {
	return { code: 200, body: { templates: PROJECT_TEMPLATES } };
}

export function project_import_url(args) {
	args = (type(args) == 'object') ? args : {};

	let url = trim(args.url ?? '');

	if (!match(url, /^https?:\/\/\S+$/))
		return err(400, 'An http(s) URL is required');

	if (match(url, /:\/\/[^\/]*@/))
		return err(400, 'Credentials in URLs are not supported');

	let wget = find_bin([ '/usr/bin/wget', '/bin/wget' ]);
	let curl = find_bin([ '/usr/bin/curl', '/bin/curl' ]);

	if (!wget && !curl)
		return err(501, 'Neither wget nor curl is available');

	let clean = split(url, '?');
	let name = trim(args.name ?? '') || normalize_name(basename(clean[0]));

	if (!valid_project(name))
		return err(400, 'Invalid project name');

	let conf = settings();
	let root = conf.roots[0];

	if (!is_dir(root)) {
		mkdir_p(root, 0o755);

		if (!is_dir(root))
			return err(500, 'Unable to create the project root');
	}

	let dir = `${root}/${name}`;

	if (fs.lstat(dir))
		return err(409, 'Project directory already exists');

	let tmp = tmp_path('dockerman-url');
	let result;

	// /tmp is RAM: stop reading after MAX_EDIT_BYTES + 1 instead of
	// downloading an arbitrarily large file first and checking afterwards.
	//
	// The time limit has to sit on the fetcher itself: busybox `timeout`
	// only kills the process it started, so wrapping the whole shell would
	// leave wget running and holding the output pipe, blocking rpcd until
	// the download ends. 15s keeps the call below LuCI's RPC timeout.
	let fetch = [];
	let tb = timeout_bin();

	if (tb)
		push(fetch, tb, `${URL_TIMEOUT}`);

	if (wget)
		push(fetch, wget, '-q', '-T', `${URL_TIMEOUT}`, '-O', '-', url);
	else
		push(fetch, curl, '-fsSL', '--connect-timeout', '10', '--max-time', `${URL_TIMEOUT}`, url);
	let shell = [ '/bin/sh', '-c',
		'out="$1"; max="$2"; shift 2; set -o pipefail 2>/dev/null; "$@" | head -c "$max" > "$out"',
		'sh', tmp, `${MAX_EDIT_BYTES + 1}` ];

	for (let a in fetch)
		push(shell, a);

	// No outer timeout: the fetcher carries its own (see above)
	result = run_capture(shell, 0);

	// head closing the pipe early makes the fetcher fail with SIGPIPE:
	// that is the "too large" case, not a download error.
	if (result.code != 0 && (fs.stat(tmp)?.size ?? 0) > MAX_EDIT_BYTES)
		result.code = 0;

	if (result.code != 0) {
		try { fs.unlink(tmp); } catch (e) { }
		return err(502, 'Unable to download the URL');
	}

	let st = fs.stat(tmp);

	if (!st || st.size == 0 || st.size > MAX_EDIT_BYTES) {
		try { fs.unlink(tmp); } catch (e) { }
		return err(413, 'The downloaded file is empty or too large');
	}

	let content = read_text(tmp) ?? '';

	try { fs.unlink(tmp); } catch (e) { }

	if (!has_top_level_services(content))
		return err(400, 'The URL does not return a Compose file');

	try {
		fs.mkdir(dir, 0o755);
	}
	catch (e) {
		return err(500, `Unable to create the project directory: ${e}`);
	}

	if (!is_dir(dir))
		return err(500, 'Unable to create the project directory');

	if (!safe_write(`${dir}/compose.yaml`, content, 0o644)) {
		rmrf(dir);
		return err(500, 'Unable to write the Compose file');
	}

	return { code: 200, body: { project: name, dir: dir, source: url } };
}

export function project_import_git(args) {
	args = (type(args) == 'object') ? args : {};

	let url = trim(args.url ?? '');

	if (!match(url, /^(https?|git):\/\/\S+$/))
		return err(400, 'An http(s) or git:// repository URL is required');

	if (match(url, /:\/\/[^\/]*@/))
		return err(400, 'Credentials in URLs are not supported');

	let git = find_bin([ '/usr/bin/git', '/bin/git' ]);

	if (!git)
		return err(501, 'git is not installed');

	let clean = split(url, '/');
	let base = clean[length(clean) - 1] ?? '';
	let idx = index(base, '.');
	let name = trim(args.name ?? '') || normalize_name(idx > 0 ? substr(base, 0, idx) : base);

	if (!valid_project(name))
		return err(400, 'Invalid project name');

	let conf = settings();
	let root = conf.roots[0];

	if (!is_dir(root)) {
		mkdir_p(root, 0o755);

		if (!is_dir(root))
			return err(500, 'Unable to create the project root');
	}

	let dir = `${root}/${name}`;

	if (fs.lstat(dir))
		return err(409, 'Project directory already exists');

	let clone = [];
	let tb = timeout_bin();
	let env_bin = find_bin([ '/usr/bin/env', '/bin/env' ]);

	if (tb)
		push(clone, tb, '180');

	if (env_bin)
		push(clone, env_bin, 'GIT_TERMINAL_PROMPT=0');

	push(clone, git, 'clone', '--depth', '1', url, dir);

	return launch_job(name, 'clone', `Clone ${name}`, [ clone ], 'text');
}

const SCHEDULE_TYPE = 'compose_update';

function schedule_find(ctx, project) {
	let found = null;

	ctx.foreach(CONFIG, SCHEDULE_TYPE, function(sid) {
		if (ctx.get(CONFIG, sid, 'project') == project)
			found = sid;
	});

	return found;
}

function schedule_entry(ctx, sid) {
	return {
		project: ctx.get(CONFIG, sid, 'project') ?? '',
		enabled: ctx.get(CONFIG, sid, 'enabled') == '1',
		interval: int(ctx.get(CONFIG, sid, 'interval') ?? 24),
		last: int(ctx.get(CONFIG, sid, 'last') ?? 0),
		profiles: parse_profiles(ctx.get(CONFIG, sid, 'profiles')) ?? []
	};
}

export function schedule_list() {
	let ctx = cursor();
	let schedules = [];

	try {
		ctx.load(CONFIG);

		ctx.foreach(CONFIG, SCHEDULE_TYPE, function(sid) {
			let entry = schedule_entry(ctx, sid);

			if (valid_project(entry.project))
				push(schedules, entry);
		});
	}
	catch (e) {
	}

	try { ctx.unload(); } catch (e) { }

	sort(schedules, function(a, b) {
		return (a.project < b.project) ? -1 : ((a.project > b.project) ? 1 : 0);
	});

	return { code: 200, body: { schedules: schedules } };
}

export function schedule_get(args) {
	args = (type(args) == 'object') ? args : {};

	let project = trim(args.project ?? '');

	if (!valid_project(project))
		return err(400, 'Invalid project name');

	for (let entry in schedule_list().body.schedules) {
		if (entry.project == project)
			return { code: 200, body: entry };
	}

	return {
		code: 200,
		body: { project: project, enabled: false, interval: 24, last: 0, profiles: [] }
	};
}

export function schedule_set(args) {
	args = (type(args) == 'object') ? args : {};

	let project = trim(args.project ?? '');
	let enabled = (args.enabled === true || args.enabled == '1' || args.enabled == 1);
	let interval = int(args.interval ?? 24);

	if (!valid_project(project))
		return err(400, 'Invalid project name');

	if (interval < 1 || interval > 168)
		return err(400, 'The update interval must be between 1 and 168 hours');

	let profiles = parse_profiles(args.profiles);

	if (profiles == null)
		return err(400, 'Invalid profile name');

	let ctx = cursor();

	try {
		ctx.load(CONFIG);

		let sid = schedule_find(ctx, project);

		if (!sid)
			sid = ctx.add(CONFIG, SCHEDULE_TYPE);

		ctx.set(CONFIG, sid, 'project', project);
		ctx.set(CONFIG, sid, 'enabled', enabled ? '1' : '0');
		ctx.set(CONFIG, sid, 'interval', `${interval}`);
		if (length(profiles))
			ctx.set(CONFIG, sid, 'profiles', profiles);
		else if (ctx.get(CONFIG, sid, 'profiles') != null)
			ctx.delete(CONFIG, sid, 'profiles');

		if (ctx.get(CONFIG, sid, 'last') == null)
			ctx.set(CONFIG, sid, 'last', '0');

		ctx.commit(CONFIG);
	}
	catch (e) {
		try { ctx.unload(); } catch (e2) { }
		return err(500, `Unable to save the schedule: ${e}`);
	}

	try { ctx.unload(); } catch (e) { }

	let init = '/etc/init.d/dockerman-compose';

	try {
		if (fs.access(init, 'x')) {
			system([ init, 'enable' ]);
			system([ init, 'start' ]);
		}
	}
	catch (e) {
	}

	return schedule_get({ project: project });
}

function schedule_set_last(project, stamp) {
	let ctx = cursor();

	try {
		ctx.load(CONFIG);

		let sid = schedule_find(ctx, project);

		if (sid) {
			ctx.set(CONFIG, sid, 'last', `${stamp}`);
			ctx.commit(CONFIG);
		}
	}
	catch (e) {
	}

	try { ctx.unload(); } catch (e) { }
}

export function run_due_updates() {
	let now = time();
	let started = [];

	for (let entry in schedule_list().body.schedules) {
		if (!entry.enabled)
			continue;

		if (!entry.last) {
			schedule_set_last(entry.project, now);
			continue;
		}

		if ((now - entry.last) < entry.interval * 3600)
			continue;

		let info = project_info(entry.project);

		if (info.code != 200) {
			// The project disappeared; back off instead of retrying every minute.
			schedule_set_last(entry.project, now);
			continue;
		}

		// Only refresh projects that are actually running. A stopped project
		// would otherwise be pulled/recreated behind the user's back.
		if (!info.body.started)
			continue;

		if (!info.body.dir || !info.body.main_file) {
			schedule_set_last(entry.project, now);
			continue;
		}

		let result = start_job({
			project: entry.project,
			action: 'update',
			options: { remove_orphans: true, profiles: entry.profiles },
			services: []
		});

		if (result.code == 200) {
			schedule_set_last(entry.project, now);
			push(started, { project: entry.project, job: result.body.job });
		}
		else if (result.code != 409) {
			// 409 = another job is running: retry next minute. Anything else
			// (404/400/403/500) will not fix itself, so wait a full interval
			// instead of launching a failing job every minute.
			warn(`compose scheduler: ${entry.project}: ${result.body?.message ?? result.code}\n`);
			schedule_set_last(entry.project, now);
		}
	}

	return started;
}

export function alpha_generate(args) {
	args = (type(args) == 'object') ? args : {};

	let container = trim(args.container ?? '');

	if (!match(container, /^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$/))
		return err(400, 'Invalid container name or id');

	let result = run_capture_split(
		[ DOCKER_BIN, '-H', docker_host(), 'compose', 'alpha', 'generate', container ], 30);

	return {
		code: (result.code == 0) ? 200 : 500,
		body: {
			container: container,
			output: trim(result.output),
			warning: trim(result.error) || null,
			exit: result.code
		}
	};
}
