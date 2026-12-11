'use strict';
'require rpc';

/*
Copyright 2026
Docker Compose API bindings for luci-app-dockerman
LICENSE: GPLv2.0
*/

// Compose operations are *always* performed by the router side CLI through
// ubus/controller. They must never be routed to the Docker Engine API via
// dockerman.api or preferApi(), even when dockerd is reachable over TCP.

const compose_version = rpc.declare({
	object: 'docker.compose',
	method: 'version',
});

const compose_projects = rpc.declare({
	object: 'docker.compose',
	method: 'projects',
});

const compose_project = rpc.declare({
	object: 'docker.compose',
	method: 'project',
	params: { project: '' },
});

const compose_action = rpc.declare({
	object: 'docker.compose',
	method: 'action',
	params: { project: '', action: '', services: [], profiles: [] },
});

const compose_dry_run = rpc.declare({
	object: 'docker.compose',
	method: 'dry_run',
	params: { project: '', action: '', options: {}, services: [] },
});

const compose_job_start = rpc.declare({
	object: 'docker.compose',
	method: 'job_start',
	params: { project: '', action: '', options: {}, services: [] },
});

const compose_job_list = rpc.declare({
	object: 'docker.compose',
	method: 'job_list',
	params: { project: '' },
});

const compose_job_status = rpc.declare({
	object: 'docker.compose',
	method: 'job_status',
	params: { job: '' },
});

const compose_job_stop = rpc.declare({
	object: 'docker.compose',
	method: 'job_stop',
	params: { job: '' },
});

const compose_settings_get = rpc.declare({
	object: 'docker.compose',
	method: 'settings_get',
});

const compose_settings_set = rpc.declare({
	object: 'docker.compose',
	method: 'settings_set',
	params: { roots: [], backup_keep: 10, job_keep_hours: 24, log_max_bytes: 4194304 },
});

const compose_file_read = rpc.declare({
	object: 'docker.compose',
	method: 'file_read',
	params: { project: '', file: '' },
});

const compose_file_write = rpc.declare({
	object: 'docker.compose',
	method: 'file_write',
	params: { project: '', file: '', content: '' },
});

const compose_file_delete = rpc.declare({
	object: 'docker.compose',
	method: 'file_delete',
	params: { project: '', file: '' },
});

const compose_backups = rpc.declare({
	object: 'docker.compose',
	method: 'backups',
	params: { project: '' },
});

const compose_backup_read = rpc.declare({
	object: 'docker.compose',
	method: 'backup_read',
	params: { project: '', backup: '' },
});

const compose_backup_diff = rpc.declare({
	object: 'docker.compose',
	method: 'backup_diff',
	params: { project: '', backup: '' },
});

const compose_backup_restore = rpc.declare({
	object: 'docker.compose',
	method: 'backup_restore',
	params: { project: '', backup: '' },
});

const compose_backup_delete = rpc.declare({
	object: 'docker.compose',
	method: 'backup_delete',
	params: { project: '', backup: '' },
});

const compose_config = rpc.declare({
	object: 'docker.compose',
	method: 'config',
	params: { project: '' },
});

const compose_project_create = rpc.declare({
	object: 'docker.compose',
	method: 'project_create',
	params: { name: '', content: '', env: '' },
});

const compose_project_import = rpc.declare({
	object: 'docker.compose',
	method: 'project_import',
	params: { path: '', name: '', mode: 'copy' },
});

const compose_project_rename = rpc.declare({
	object: 'docker.compose',
	method: 'project_rename',
	params: { project: '', name: '' },
});

const compose_project_clone = rpc.declare({
	object: 'docker.compose',
	method: 'project_clone',
	params: { project: '', name: '' },
});

const compose_run_convert = rpc.declare({
	object: 'docker.compose',
	method: 'run_convert',
	params: { command: '' },
});

const compose_services = rpc.declare({
	object: 'docker.compose',
	method: 'services',
	params: { project: '' },
});

const compose_service_action = rpc.declare({
	object: 'docker.compose',
	method: 'service_action',
	params: { project: '', service: '', action: '', profiles: [] },
});

const compose_project_detail = rpc.declare({
	object: 'docker.compose',
	method: 'project_detail',
	params: { project: '' },
});

const compose_project_delete = rpc.declare({
	object: 'docker.compose',
	method: 'project_delete',
	params: { project: '', remove_volumes: false, remove_images: false, keep_files: false, profiles: [] },
});

const compose_templates = rpc.declare({
	object: 'docker.compose',
	method: 'templates',
});

const compose_import_url = rpc.declare({
	object: 'docker.compose',
	method: 'import_url',
	params: { url: '', name: '' },
});

const compose_import_git = rpc.declare({
	object: 'docker.compose',
	method: 'import_git',
	params: { url: '', name: '' },
});

const compose_schedule_list = rpc.declare({
	object: 'docker.compose',
	method: 'schedule_list',
});

const compose_schedule_get = rpc.declare({
	object: 'docker.compose',
	method: 'schedule_get',
	params: { project: '' },
});

const compose_schedule_set = rpc.declare({
	object: 'docker.compose',
	method: 'schedule_set',
	params: { project: '', enabled: false, interval: 24, profiles: [] },
});

const compose_alpha_generate = rpc.declare({
	object: 'docker.compose',
	method: 'alpha_generate',
	params: { container: '' },
});

function composeBaseUrl() {
	return L.url('admin/docker/compose');
}

function jobLog(job, offset) {
	return new Promise(function(resolve, reject) {
		const xhr = new XMLHttpRequest();

		xhr.open('GET', `${composeBaseUrl()}/joblog?job=${encodeURIComponent(job)}&offset=${offset | 0}`);
		xhr.setRequestHeader('X-Requested-With', 'XMLHttpRequest');
		xhr.timeout = 30000;

		xhr.onload = function() {
			if (xhr.status !== 200) {
				reject(new Error(xhr.responseText || xhr.statusText || 'Request failed'));
				return;
			}

			const exitHeader = xhr.getResponseHeader('X-Exit');

			resolve({
				data: xhr.responseText || '',
				offset: parseInt(xhr.getResponseHeader('X-Offset')) || 0,
				running: xhr.getResponseHeader('X-Running') === '1',
				exit: (exitHeader == null || exitHeader === '') ? null : parseInt(exitHeader),
				status: xhr.getResponseHeader('X-Job-Status') || ''
			});
		};

		xhr.onerror = function() {
			reject(new Error('Network error while reading the job output'));
		};

		xhr.ontimeout = function() {
			reject(new Error('Timed out while reading the job output'));
		};

		xhr.send();
	});
}

return L.Class.extend({
	version: compose_version,
	projects: compose_projects,
	project: compose_project,
	action: compose_action,
	dryRun: compose_dry_run,
	jobStart: compose_job_start,
	jobList: compose_job_list,
	jobStatus: compose_job_status,
	jobStop: compose_job_stop,
	settingsGet: compose_settings_get,
	settingsSet: compose_settings_set,

	fileRead: compose_file_read,
	fileWrite: compose_file_write,
	fileDelete: compose_file_delete,
	backups: compose_backups,
	backupRead: compose_backup_read,
	backupDiff: compose_backup_diff,
	backupRestore: compose_backup_restore,
	backupDelete: compose_backup_delete,
	configCheck: compose_config,
	projectCreate: compose_project_create,
	projectImport: compose_project_import,
	projectRename: compose_project_rename,
	projectClone: compose_project_clone,
	runConvert: compose_run_convert,

	services: compose_services,
	serviceAction: compose_service_action,
	projectDetail: compose_project_detail,
	projectDelete: compose_project_delete,
	templates: compose_templates,
	importUrl: compose_import_url,
	importGit: compose_import_git,
	scheduleList: compose_schedule_list,
	scheduleGet: compose_schedule_get,
	scheduleSet: compose_schedule_set,
	alphaGenerate: compose_alpha_generate,

	jobLog: jobLog,

	jobDownloadUrl: function(job) {
		return `${composeBaseUrl()}/download?job=${encodeURIComponent(job)}`;
	},

	fileDownloadUrl: function(project, file) {
		return `${composeBaseUrl()}/download?project=${encodeURIComponent(project)}&file=${encodeURIComponent(file)}`;
	}
});
