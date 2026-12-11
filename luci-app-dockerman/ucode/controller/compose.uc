// Docker Compose streaming endpoints
// Copyright 2026
// Licensed to the public under the AGPL-3.0 license.

'use strict';

import * as fs from 'fs';
import * as http from 'luci.http';
import * as dc from 'luci.dockerman_compose';

const CHUNK_SIZE = 65536;

let ComposeController = {

	compose_joblog: function() {
		let job = http.formvalue('job') ?? '';
		let offset = int(http.formvalue('offset') ?? 0);
		let result = dc.job_read(job, offset, CHUNK_SIZE);

		if (result.code != 200) {
			http.status(result.code, (result.code == 404) ? 'Not Found' : 'Bad Request');
			http.prepare_content('text/plain; charset=utf-8');
			http.write(result.body.message ?? 'Bad request');
			return;
		}

		http.header('Cache-Control', 'no-store');
		http.header('X-Offset', `${result.body.offset}`);
		http.header('X-Running', result.body.running ? '1' : '0');
		http.header('X-Exit', (result.body.exit == null) ? '' : `${result.body.exit}`);
		http.header('X-Job-Status', result.body.status ?? '');
		http.prepare_content('text/plain; charset=utf-8');
		http.write(result.body.data ?? '');
	},

	compose_download: function() {
		let job = http.formvalue('job');
		let project = http.formvalue('project');
		let file = http.formvalue('file');
		let path = null;
		let filename = 'compose.log';

		if (job != null && job != '') {
			path = dc.job_log_path(job);
			filename = `compose-${job}.log`;
		}
		else if (project != null && project != '' && file != null && file != '') {
			path = dc.project_file_path(project, file);
			filename = file;
		}

		if (!path) {
			http.status(404, 'Not Found');
			http.prepare_content('text/plain; charset=utf-8');
			http.write('File not found');
			return;
		}

		let handle = null;

		try {
			handle = fs.open(path, 'r');
		}
		catch (e) {
			handle = null;
		}

		if (!handle) {
			http.status(500, 'Internal Server Error');
			http.prepare_content('text/plain; charset=utf-8');
			http.write('Unable to open file');
			return;
		}

		http.header('Content-Disposition', `attachment; filename="${filename}"`);
		http.header('Cache-Control', 'no-store');

		// Do not send Content-Length: job logs may still grow while being
		// downloaded. uhttpd will use chunked transfer encoding instead.
		http.prepare_content('application/octet-stream');

		while (true) {
			let chunk;

			try {
				chunk = handle.read(CHUNK_SIZE);
			}
			catch (e) {
				break;
			}

			if (chunk == null || chunk == '')
				break;

			if (!http.write(chunk))
				break;
		}

		try { handle.close(); } catch (e) { }
	}
};

return ComposeController;
