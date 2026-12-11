'use strict';
'require form';
'require poll';
'require ui';
'require dockerman.common as dm2';
'require dockerman.compose as dc';

/*
Copyright 2026
Docker Compose project manager for LuCI
LICENSE: GPLv2.0
*/

return dm2.dv.extend({
	load() {
		return Promise.all([
			dc.projects(),
			L.resolveDefault(dm2.container_list({ query: { all: true } }), { code: 500, body: [] }),
			L.resolveDefault(dc.jobList({}), { code: 200, body: { jobs: [] } }),
			L.resolveDefault(dc.version(), { code: 500, body: { installed: false } })
		]);
	},

	render([projects, containers, jobs, version]) {
		if (projects?.code !== 200) {
			return E('div', { 'class': 'cbi-section' }, [
				E('p', {}, projects?.body?.message || _('Failed to load Compose projects.'))
			]);
		}

		const view = this;
		let project_list = projects.body.projects || [];
		let roots = projects.body.roots || [];
		let daemon_ok = projects.body.daemon !== false;
		let daemon_error = projects.body.error || '';
		let container_list = Array.isArray(containers?.body) ? containers.body : [];
		let job_list = jobs?.body?.jobs || [];
		let compose_info = version?.body || {};

		view.compose_info = compose_info;

		let map;

		const projectStats = () => {
			const stats = {};

			for (const cont of container_list) {
				const labels = cont?.Labels || {};
				const project = labels['com.docker.compose.project'];

				if (!project)
					continue;

				const service = labels['com.docker.compose.service'] || '';
				const state = String(cont?.State || '').toLowerCase();

				if (!stats[project])
					stats[project] = { total: 0, active: 0, services: new Set() };

				stats[project].total++;

				if (state === 'running' || state === 'restarting' || state === 'paused')
					stats[project].active++;

				if (service)
					stats[project].services.add(service);
			}

			return stats;
		};

		const stateLabel = (project, stats) => {
			const s = stats[project.name] || { total: 0, active: 0 };

			if (s.total > 0 && s.active === s.total)
				return { text: _('Running'), state: 'running' };

			if (s.active > 0)
				return { text: _('Partial'), state: 'paused' };

			if (s.total > 0)
				return { text: _('Stopped'), state: 'stopped' };

			if (project.started)
				return { text: _('Running'), state: 'running' };

			return { text: _('Not started'), state: 'stopped' };
		};

		const serviceLabel = (project, stats) => {
			const s = stats[project.name];

			if (s && s.total > 0)
				return `${s.active}/${s.total}`;

			if (project.service_count > 0)
				return `${project.service_count}`;

			return '—';
		};

		const badge = (text, color) => E('span', {
			'style': `display:inline-block;margin-left:6px;padding:0 5px;border-radius:3px;font-size:0.8em;background:${color};color:#fff;`
		}, [ text ]);

		const buildProjectActions = (project, stats) => {
			const s = stats[project.name] || { total: 0, active: 0 };
			const hasFiles = !!project.main_file && !project.missing_files && project.writable;
			const hasContainers = s.total > 0;
			const canStart = hasFiles || hasContainers;

			const start = E('button', {
				'class': 'cbi-button cbi-button-positive',
				'title': hasContainers ? _('Start the existing containers of this project')
					: _('Create and start the project'),
				'disabled': canStart ? null : true,
				'click': () => {
					if (hasContainers)
						return view.runAction(project, 'start', _('Start project'));
					else
						return view.runJob(project, 'up', { remove_orphans: true },
							_('Up project') + ': ' + project.name);
				}
			}, [ _('Start') ]);

			const stop = E('button', {
				'class': 'cbi-button cbi-button-neutral',
				'title': _('Stop the project'),
				'disabled': hasContainers ? null : true,
				'click': () => view.runAction(project, 'stop', _('Stop project'))
			}, [ _('Stop') ]);

			const restart = E('button', {
				'class': 'cbi-button cbi-button-neutral',
				'title': _('Restart the project'),
				'disabled': hasContainers ? null : true,
				'click': () => view.runAction(project, 'restart', _('Restart project'))
			}, [ _('Restart') ]);

			const up = E('button', {
				'class': 'cbi-button cbi-button-positive',
				'title': _('Recreate and start the project (up -d)'),
				'disabled': hasFiles ? null : true,
				'click': () => view.runJob(project, 'up', { remove_orphans: true },
					_('Up project') + ': ' + project.name)
			}, [ _('Up') ]);

			const update = E('button', {
				'class': 'cbi-button cbi-button-action',
				'title': _('Pull images and recreate the project'),
				'disabled': hasFiles ? null : true,
				'click': () => view.runJob(project, 'update', { remove_orphans: true },
					_('Update project') + ': ' + project.name)
			}, [ _('Update') ]);

			const down = E('button', {
				'class': 'cbi-button cbi-button-negative',
				'title': _('Remove the containers and networks of this project'),
				'disabled': (project.started || hasContainers) ? null : true,
				'click': () => {
					view.confirm(_('Down project'),
						_('Are you sure you want to remove the containers and networks of project "%s"?').format(project.name)
					).then((ok) => {
						if (ok)
							view.runJob(project, 'down', { remove_orphans: true },
								_('Down project') + ': ' + project.name);
					});
				}
			}, [ _('Down') ]);

			const preview = E('button', {
				'class': 'cbi-button',
				'title': _('Preview the up operation with --dry-run'),
				'disabled': hasFiles ? null : true,
				'click': () => {
					dc.dryRun({ project: project.name, action: 'up', options: { remove_orphans: true } })
						.then((res) => {
							view.showResult(_('Preview') + ': ' + project.name,
								res?.body?.output || res?.body?.message || _('No output'), res?.code !== 200);
						})
						.catch((e) => view.showResult(_('Preview'), e.message || String(e), true));
				}
			}, [ _('Preview') ]);

			return E('div', {}, [
				E('div', { 'style': 'display:flex;flex-wrap:wrap;gap:4px;' }, [
					start, stop, restart, up, update, down, preview
				]),
				E('div', { 'style': 'display:flex;flex-wrap:wrap;gap:4px;margin-top:4px;' }, [
					E('button', {
						'class': 'cbi-button cbi-button-action',
						'title': _('Edit the Compose files of this project'),
						'disabled': project.writable ? null : true,
						'click': () => view.openEditor(project)
					}, [ _('Edit') ]),
					E('button', {
						'class': 'cbi-button',
						'title': _('Rename, clone or schedule this project'),
						'disabled': project.writable ? null : true,
						'click': () => view.openManage(project)
					}, [ _('Manage') ]),
					E('button', {
						'class': 'cbi-button',
						'title': _('Inspect services, ports, health and resources'),
						'disabled': project.dir ? null : true,
						'click': () => view.openDetails(project)
					}, [ _('Details') ]),
					E('button', {
						'class': 'cbi-button',
						'title': _('Follow the project logs in a background job'),
						'disabled': (project.dir && project.main_file && !project.missing_files) ? null : true,
						'click': () => view.runJob(project, 'logs', { tail: 200 },
							_('Logs') + ': ' + project.name)
					}, [ _('Logs') ]),
					E('button', {
						'class': 'cbi-button cbi-button-negative',
						'title': _('Delete the project directory and its containers'),
						'disabled': project.writable ? null : true,
						'click': () => view.openDelete(project)
					}, [ _('Delete') ])
				])
			]);
		};

		const buildJobActions = (job) => {
			const buttons = [
				E('button', {
					'class': 'cbi-button cbi-button-action',
					'click': () => view.openJobOutput(job.id, job.title)
				}, [ _('Open output') ]),
				E('a', {
					'class': 'cbi-button',
					'href': dc.jobDownloadUrl(job.id)
				}, [ _('Download log') ])
			];

			if (job.running) {
				buttons.push(E('button', {
					'class': 'cbi-button cbi-button-negative',
					'click': () => {
						view.confirm(_('Stop job'), _('Stop the running job "%s"?').format(job.title))
							.then((ok) => {
								if (!ok)
									return;

								dc.jobStop({ job: job.id }).then(() => view.refresh()).catch((e) => {
									view.showResult(_('Stop job'), e.message || String(e), true);
								});
							});
					}
				}, [ _('Stop') ]));
			}

			return E('div', { 'style': 'display:flex;flex-wrap:wrap;gap:4px;' }, buttons);
		};

		const getProjectRows = (stats) => {
			const rows = [];

			for (const project of project_list) {
				const state = stateLabel(project, stats);
				const nameCell = E('div', {}, [
					view.wrapStatusText(project.name, state.state, 'font-weight:600;'),
					project.external ? badge(_('External'), '#6c757d') : '',
					project.duplicate ? badge(_('Duplicate name'), '#d9534f') : '',
					project.missing_files ? badge(_('No compose file'), '#d9534f') : ''
				]);

				rows.push({
					project: nameCell,
					state: E('span', {}, [ state.text ]),
					services: serviceLabel(project, stats),
					path: E('div', { 'style': 'font-family:monospace;font-size:0.9em;word-break:break-all;' },
						[ project.dir || _('Unknown') ]),
					actions: buildProjectActions(project, stats)
				});
			}

			return rows;
		};

		const getJobRows = () => {
			const visible = job_list.filter((job) => job.running).slice(0, 10);

			if (!visible.length) {
				return [{
					job: E('span', { 'style': 'opacity:0.7;' }, [ _('No active jobs.') ]),
					status: '',
					created: '',
					actions: ''
				}];
			}

			return visible.map((job) => ({
				job: E('div', {}, [
					E('div', {}, [ job.title || job.id ]),
					E('div', { 'style': 'font-family:monospace;font-size:0.8em;opacity:0.7;' }, [ job.id ])
				]),
				status: view.wrapStatusText(job.status, job.status === 'running' ? 'running' : 'stopped'),
				created: view.buildTimeString(job.created),
				actions: buildJobActions(job)
			}));
		};

		const totals = (stats) => {
			let running = 0, stopped = 0, external = 0;

			for (const project of project_list) {
				const s = stats[project.name] || { total: 0, active: 0 };

				if (s.active > 0)
					running++;
				else
					stopped++;

				if (project.external)
					external++;
			}

			return { running, stopped, external };
		};

		let description = _('Compose projects discovered via the Docker daemon and the configured project roots.');

		if (!compose_info.installed) {
			description += '<br /><strong style="color:#d9534f;">' +
				_('Compose CLI is not available. Install the docker-compose package.') + '</strong>';
		}

		if (!daemon_ok) {
			description += '<br /><strong style="color:#f39c12;">' +
				_('The Docker daemon is not reachable, showing projects found on disk only.') +
				(daemon_error ? ' (' + view.escapeHtml(daemon_error) + ')' : '') + '</strong>';
		}

		if (roots.length)
			description += '<br />' + _('Project roots') + ': <code>' + roots.map(view.escapeHtml).join(', ') + '</code>';

		if (compose_info.installed) {
			const caps = [];

			if (compose_info.version)
				caps.push('Compose ' + view.escapeHtml(compose_info.version));

			if (compose_info.engine_api)
				caps.push('API ' + view.escapeHtml(compose_info.engine_api));

			caps.push(compose_info.jobs_supported ? _('Engine jobs supported') : _('Engine jobs need API 1.57+'));
			caps.push(compose_info.models_supported ? _('Docker Model supported') : _('Docker Model not available'));

			description += '<br />' + caps.join(' · ');
		}

		map = new form.JSONMap({ job: getJobRows(), project: getProjectRows(projectStats()) },
			_('Docker - Compose'), description);
		map.submit = false;
		map.reset = false;

		let jobSection, projectSection;

		jobSection = map.section(form.TableSection, 'job', _('Active jobs'));
		jobSection.anonymous = true;
		jobSection.nodescriptions = true;
		jobSection.addremove = false;
		jobSection.option(form.DummyValue, 'job', _('Job')).rawhtml = true;
		jobSection.option(form.DummyValue, 'status', _('Status')).rawhtml = true;
		jobSection.option(form.DummyValue, 'created', _('Created')).rawhtml = true;
		jobSection.option(form.DummyValue, 'actions', _('Actions')).rawhtml = true;

		projectSection = map.section(form.TableSection, 'project', _('Compose projects'));
		projectSection.anonymous = true;
		projectSection.nodescriptions = true;
		projectSection.addremove = false;
		projectSection.filterrow = true;
		projectSection.sortable = true;
		projectSection.option(form.DummyValue, 'project', _('Project')).rawhtml = true;
		projectSection.option(form.DummyValue, 'state', _('Status')).rawhtml = true;
		projectSection.option(form.DummyValue, 'services', _('Services')).rawhtml = true;
		projectSection.option(form.DummyValue, 'path', _('Path')).rawhtml = true;
		projectSection.option(form.DummyValue, 'actions', _('Actions')).rawhtml = true;

		const updateFooter = (stats) => {
			const t = totals(stats);

			projectSection.footer = [
				`${_('Total')} ${project_list.length}`,
				[
					`${_('Running')} ${t.running}`,
					E('br'),
					`${_('Stopped')} ${t.stopped}`
				],
				`${_('External')} ${t.external}`,
				'',
				''
			];
		};

		updateFooter(projectStats());

		let pending = null;

		this.refresh = () => {
			if (pending)
				return pending;

			pending = this.load().then(([projects2, containers2, jobs2, version2]) => {
				if (projects2?.code !== 200)
					return;

				project_list = projects2.body.projects || [];
				roots = projects2.body.roots || [];
				daemon_ok = projects2.body.daemon !== false;
				daemon_error = projects2.body.error || '';
				container_list = Array.isArray(containers2?.body) ? containers2.body : [];
				job_list = jobs2?.body?.jobs || [];
				compose_info = version2?.body || {};

				view.compose_info = compose_info;

				const stats = projectStats();

				map.data = new map.data.constructor({
					job: getJobRows(),
					project: getProjectRows(stats)
				});

				updateFooter(stats);

				return map.render();
			}).catch((e) => {
				console.warn('Failed to refresh Compose projects', e);
			}).finally(() => {
				pending = null;
			});

			return pending;
		};

		poll.add(L.bind(this.refresh, this), 8);

		const toolbar = E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, [ _('Project tools') ]),
			E('div', { 'style': 'display:flex;flex-wrap:wrap;gap:6px;' }, [
				E('button', {
					'class': 'cbi-button cbi-button-positive',
					'click': () => view.openCreateProject()
				}, [ _('New project') ]),
				E('button', {
					'class': 'cbi-button',
					'click': () => view.openImportProject()
				}, [ _('Import directory') ]),
				E('button', {
					'class': 'cbi-button',
					'click': () => view.openImportUrl()
				}, [ _('Import URL / Git') ]),
				E('button', {
					'class': 'cbi-button',
					'click': () => view.openRunConvert()
				}, [ _('Convert docker run') ])
			])
		]);

		return E('div', {}, [ toolbar, map.render() ]);
	},

	escapeHtml(text) {
		return String(text ?? '').replace(/[&<>"']/g, (c) => ({
			'&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#039;'
		}[c]));
	},

	confirm(title, message) {
		return new Promise((resolve) => {
			ui.showModal(title, [
				E('p', {}, message),
				E('div', { 'class': 'right' }, [
					E('button', {
						'class': 'cbi-button cbi-button-neutral',
						'click': () => { ui.hideModal(); resolve(false); }
					}, [ _('Cancel') ]),
					' ',
					E('button', {
						'class': 'cbi-button cbi-button-negative',
						'click': () => { ui.hideModal(); resolve(true); }
					}, [ _('Confirm') ])
				])
			]);
		});
	},

	showResult(title, message, isError) {
		ui.showModal(title, [
			E('pre', {
				'style': 'max-height:55vh;overflow:auto;white-space:pre-wrap;word-break:break-word;' +
					(isError ? 'color:#d9534f;' : '')
			}, [ message || _('No output') ]),
			E('div', { 'class': 'right' }, [
				E('button', {
					'class': 'cbi-button',
					'click': ui.hideModal
				}, [ _('Close') ])
			])
		]);
	},

	runAction(project, action, label) {
		this.showNotification(label, _('Running…'), 1500, 'info');

		return dc.action({ project: project.name, action: action, services: [] })
			.then((res) => {
				if (res?.code === 200) {
					this.showNotification(label, _('OK'), 3000, 'success');
				}
				else {
					this.showResult(label,
						res?.body?.output || res?.body?.message || _('Operation failed'), true);
				}

				return this.refresh();
			})
			.catch((e) => {
				this.showResult(label, e.message || String(e), true);
			});
	},

	runJob(project, action, options, title) {
		return dc.jobStart({
			project: project.name,
			action: action,
			options: options || {},
			services: []
		}).then((res) => {
			if (res?.code !== 200) {
				this.showResult(title, res?.body?.message || _('Operation failed'), true);
				return;
			}

			this.openJobOutput(res.body.job, res.body.title || title);
			this.refresh();
		}).catch((e) => {
			this.showResult(title, e.message || String(e), true);
		});
	},

	openEditor(project) {
		const view = this;
		const known = [ 'compose.yaml', 'compose.override.yaml', '.env' ];
		const files = Array.from(new Set([ ...(project.files || []), ...known ]));
		let current = project.main_file || 'compose.yaml';
		let dirty = false;

		const textarea = E('textarea', {
			'spellcheck': 'false',
			'style': 'width:100%;height:46vh;min-height:240px;font-family:monospace;font-size:0.9em;white-space:pre;'
		});
		const status = E('p', { 'style': 'margin:6px 0;' }, '');
		const output = E('pre', {
			'style': 'display:none;max-height:30vh;overflow:auto;white-space:pre-wrap;word-break:break-word;' +
				'background:#f5f5f5;padding:8px;margin:6px 0;'
		});
		const backupBox = E('div', { 'style': 'display:none;margin:6px 0;' });
		const fileSelect = E('select', { 'class': 'cbi-input-select' });

		for (const name of files)
			fileSelect.appendChild(E('option', { 'value': name }, [ name ]));

		fileSelect.value = current;

		const newFile = E('input', {
			'class': 'cbi-input-text',
			'placeholder': _('New file name'),
			'style': 'width:14em;'
		});

		const setStatus = (text, color) => {
			status.textContent = text || '';
			status.style.color = color || '';
		};

		const setOutput = (text, isError) => {
			output.style.display = '';
			output.style.color = isError ? '#d9534f' : '';
			output.textContent = text || _('No output');
		};

		const showLine = (line) => {
			if (!line)
				return;

			const content = textarea.value;
			let pos = 0;

			for (let i = 1; i < line; i++) {
				const idx = content.indexOf('\n', pos);

				if (idx < 0)
					break;

				pos = idx + 1;
			}

			let end = content.indexOf('\n', pos);

			if (end < 0)
				end = content.length;

			textarea.focus();
			textarea.setSelectionRange(pos, end);
		};

		const addFileOption = (name) => {
			if (!Array.from(fileSelect.options).some((o) => o.value === name))
				fileSelect.appendChild(E('option', { 'value': name }, [ name ]));
		};

		const load = (file) => {
			current = file;
			dirty = false;
			setStatus(_('Loading…'));
			output.style.display = 'none';
			backupBox.style.display = 'none';

			dc.fileRead({ project: project.name, file: file }).then((res) => {
				if (res?.code !== 200) {
					textarea.value = '';
					setStatus(res?.body?.message || _('Unable to load the file'), '#d9534f');
					return;
				}

				textarea.value = res.body.content || '';
				setStatus(res.body.exists
					? _('Loaded %s').format(file)
					: _('This file does not exist yet. Saving will create it.'));
			}).catch((e) => {
				setStatus(e.message || String(e), '#d9534f');
			});
		};

		const save = () => {
			setStatus(_('Saving…'));

			dc.fileWrite({ project: project.name, file: current, content: textarea.value }).then((res) => {
				if (res?.code !== 200) {
					setStatus(res?.body?.message || _('Unable to save the file'), '#d9534f');
					return;
				}

				dirty = false;
				addFileOption(current);
				setStatus(res.body.backup
					? _('Saved. The previous version was backed up as %s.').format(res.body.backup)
					: _('Saved.'), '#2ecc71');
				view.refresh();
			}).catch((e) => {
				setStatus(e.message || String(e), '#d9534f');
			});
		};

		const validate = () => {
			setStatus(_('Validating…'));

			dc.configCheck({ project: project.name }).then((res) => {
				if (res?.code !== 200) {
					setStatus(res?.body?.message || _('Validation failed'), '#d9534f');
					return;
				}

				if (res.body.ok) {
					setStatus(res.body.warning || _('The Compose configuration is valid.'), '#2ecc71');
					return;
				}

				setStatus(res.body.error || _('Validation failed'), '#d9534f');
				showLine(res.body.line);
			}).catch((e) => {
				setStatus(e.message || String(e), '#d9534f');
			});
		};

		const merged = () => {
			setStatus(_('Loading the merged configuration…'));

			dc.configCheck({ project: project.name }).then((res) => {
				if (res?.code !== 200) {
					setStatus(res?.body?.message || _('Unable to load the configuration'), '#d9534f');
					return;
				}

				if (!res.body.ok) {
					setOutput(res.body.error || _('Validation failed'), true);
					setStatus(_('Validation failed'), '#d9534f');
					return;
				}

				setOutput(JSON.stringify(res.body.config, null, 2), false);
				setStatus(_('Merged configuration loaded. Secret values are masked.'), '#2ecc71');
			}).catch((e) => {
				setStatus(e.message || String(e), '#d9534f');
			});
		};

		const showDiff = (backup) => {
			dc.backupDiff({ project: project.name, backup: backup }).then((res) => {
				if (res?.code !== 200) {
					setOutput(res?.body?.message || _('Unable to load the diff'), true);
					return;
				}

				setOutput(res.body.diff || _('No changes'), false);
			}).catch((e) => {
				setOutput(e.message || String(e), true);
			});
		};

		const loadBackups = () => {
			backupBox.style.display = '';
			backupBox.innerHTML = '';
			backupBox.appendChild(E('p', { 'style': 'font-weight:600;margin:4px 0;' }, [ _('Backups') ]));

			dc.backups({ project: project.name }).then((res) => {
				if (res?.code !== 200) {
					backupBox.appendChild(E('p', {}, [ res?.body?.message || _('Unable to load backups') ]));
					return;
				}

				const list = res.body.backups || [];

				if (!list.length) {
					backupBox.appendChild(E('p', { 'style': 'opacity:0.7;' }, [ _('No backups yet.') ]));
					return;
				}

				for (const backup of list) {
					backupBox.appendChild(E('div', {
						'style': 'display:flex;gap:6px;align-items:center;flex-wrap:wrap;' +
							'border-top:1px solid #ddd;padding:4px 0;'
					}, [
						E('span', { 'style': 'font-family:monospace;' },
							[ new Date((backup.time || 0) * 1000).toLocaleString() ]),
						E('span', {}, [ backup.file ]),
						E('span', { 'style': 'opacity:0.7;' }, [ `${backup.size} B` ]),
						E('button', {
							'class': 'cbi-button',
							'click': () => showDiff(backup.name)
						}, [ _('Diff') ]),
						E('button', {
							'class': 'cbi-button cbi-button-action',
							'click': () => {
								if (!window.confirm(_('Restore this backup? The current file is backed up first.')))
									return;

								dc.backupRestore({ project: project.name, backup: backup.name }).then((r) => {
									if (r?.code !== 200) {
										setStatus(r?.body?.message || _('Unable to restore the backup'), '#d9534f');
										return;
									}

									load(backup.file);
									setStatus(_('Backup restored.'), '#2ecc71');
									view.refresh();
								}).catch((e) => setStatus(e.message || String(e), '#d9534f'));
							}
						}, [ _('Restore') ]),
						E('button', {
							'class': 'cbi-button cbi-button-negative',
							'click': () => {
								if (!window.confirm(_('Delete this backup?')))
									return;

								dc.backupDelete({ project: project.name, backup: backup.name }).then((r) => {
									if (r?.code !== 200) {
										setStatus(r?.body?.message || _('Unable to delete the backup'), '#d9534f');
										return;
									}

									loadBackups();
								}).catch((e) => setStatus(e.message || String(e), '#d9534f'));
							}
						}, [ _('Delete') ])
					]));
				}
			}).catch((e) => {
				backupBox.appendChild(E('p', {}, [ e.message || String(e) ]));
			});
		};

		const createFile = () => {
			const name = (newFile.value || '').trim();

			if (!/^((compose|docker-compose)(\.[A-Za-z0-9_-]+)?\.ya?ml|\.env(\.[A-Za-z0-9._-]+)?)$/.test(name)) {
				setStatus(_('Invalid file name'), '#d9534f');
				return;
			}

			addFileOption(name);
			fileSelect.value = name;
			newFile.value = '';
			load(name);
		};

		const deleteFile = () => {
			if (!window.confirm(_('Delete %s? A backup is created first.').format(current)))
				return;

			dc.fileDelete({ project: project.name, file: current }).then((res) => {
				if (res?.code !== 200) {
					setStatus(res?.body?.message || _('Unable to delete the file'), '#d9534f');
					return;
				}

				const option = Array.from(fileSelect.options).find((o) => o.value === current);

				if (option)
					option.remove();

				load('compose.yaml');
				setStatus(_('File deleted.'), '#2ecc71');
				view.refresh();
			}).catch((e) => setStatus(e.message || String(e), '#d9534f'));
		};

		fileSelect.addEventListener('change', () => {
			const next = fileSelect.value;

			if (dirty && !window.confirm(_('Discard unsaved changes?'))) {
				fileSelect.value = current;
				return;
			}

			load(next);
		});

		textarea.addEventListener('input', () => {
			dirty = true;
			setStatus(_('Unsaved changes'));
		});

		textarea.addEventListener('keydown', (ev) => {
			if (ev.key === 'Tab') {
				ev.preventDefault();

				const start = textarea.selectionStart;
				const end = textarea.selectionEnd;
				const value = textarea.value;

				textarea.value = value.substring(0, start) + '  ' + value.substring(end);
				textarea.selectionStart = textarea.selectionEnd = start + 2;
				dirty = true;
			}
		});

		ui.showModal(_('Edit project') + ': ' + project.name, [
			E('div', { 'style': 'display:flex;gap:6px;align-items:center;flex-wrap:wrap;margin-bottom:6px;' }, [
				E('label', {}, [ _('File') + ':' ]),
				fileSelect,
				newFile,
				E('button', { 'class': 'cbi-button', 'click': createFile }, [ _('New file') ]),
				E('button', { 'class': 'cbi-button cbi-button-negative', 'click': deleteFile }, [ _('Delete file') ])
			]),
			textarea,
			status,
			output,
			backupBox,
			E('div', { 'style': 'display:flex;gap:6px;flex-wrap:wrap;' }, [
				E('button', { 'class': 'cbi-button cbi-button-positive', 'click': save }, [ _('Save') ]),
				E('button', { 'class': 'cbi-button cbi-button-action', 'click': validate }, [ _('Validate') ]),
				E('button', { 'class': 'cbi-button', 'click': merged }, [ _('Merged config') ]),
				E('button', { 'class': 'cbi-button', 'click': loadBackups }, [ _('Backups') ]),
				E('button', {
					'class': 'cbi-button cbi-button-neutral',
					'click': () => {
						if (dirty && !window.confirm(_('Discard unsaved changes?')))
							return;

						ui.hideModal();
					}
				}, [ _('Close') ])
			])
		]);

		load(current);
	},

	openManage(project) {
		const view = this;
		const renameInput = E('input', { 'class': 'cbi-input-text', 'value': project.name });
		const cloneInput = E('input', { 'class': 'cbi-input-text', 'value': `${project.name}-copy` });
		const status = E('p', { 'style': 'margin:6px 0;' }, '');

		const doRename = () => {
			const name = (renameInput.value || '').trim();

			if (!window.confirm(_('Rename this project? Running containers keep the old project name until they are recreated.')))
				return;

			dc.projectRename({ project: project.name, name: name }).then((res) => {
				if (res?.code !== 200) {
					status.textContent = res?.body?.message || _('Unable to rename the project');
					status.style.color = '#d9534f';
					return;
				}

				ui.hideModal();
				view.showNotification(_('Project renamed'), _('OK'), 3000, 'success');
				view.refresh();
			}).catch((e) => {
				status.textContent = e.message || String(e);
				status.style.color = '#d9534f';
			});
		};

		const doClone = () => {
			const name = (cloneInput.value || '').trim();

			dc.projectClone({ project: project.name, name: name }).then((res) => {
				if (res?.code !== 200) {
					status.textContent = res?.body?.message || _('Unable to clone the project');
					status.style.color = '#d9534f';
					return;
				}

				ui.hideModal();
				view.showNotification(_('Project cloned'), _('OK'), 3000, 'success');
				view.refresh();
			}).catch((e) => {
				status.textContent = e.message || String(e);
				status.style.color = '#d9534f';
			});
		};

		const scheduleEnabled = E('input', { 'type': 'checkbox' });
		const scheduleInterval = E('input', {
			'class': 'cbi-input-text',
			'type': 'number',
			'min': 1,
			'max': 168,
			'value': '24',
			'style': 'width:5em;'
		});
		const scheduleStatus = E('p', { 'style': 'margin:4px 0;font-size:0.9em;' }, '');
		const scheduleProfiles = E('input', {
			'class': 'cbi-input-text',
			'placeholder': 'web,debug',
			'style': 'width:12em;'
		});

		const loadSchedule = () => {
			dc.scheduleGet({ project: project.name }).then((res) => {
				if (res?.code !== 200)
					return;

				scheduleEnabled.checked = !!res.body.enabled;
				scheduleInterval.value = String(res.body.interval || 24);
				scheduleProfiles.value = (res.body.profiles || []).join(',');
				scheduleStatus.textContent = res.body.last
					? _('Last run: %s').format(new Date(res.body.last * 1000).toLocaleString())
					: _('Not run yet.');
			}).catch(() => {});
		};

		const saveSchedule = () => {
			const interval = parseInt(scheduleInterval.value) || 24;
			const profiles = (scheduleProfiles.value || '')
				.split(',').map((p) => p.trim()).filter((p) => p !== '');

			dc.scheduleSet({
				project: project.name,
				enabled: scheduleEnabled.checked,
				interval: interval,
				profiles: profiles
			}).then((res) => {
				if (res?.code !== 200) {
					scheduleStatus.textContent = res?.body?.message || _('Unable to save the schedule');
					scheduleStatus.style.color = '#d9534f';
					return;
				}

				scheduleStatus.textContent = res.body.enabled
					? _('Scheduled updates enabled every %d hours.').format(res.body.interval)
					: _('Scheduled updates disabled.');
				scheduleStatus.style.color = '#2ecc71';
			}).catch((e) => {
				scheduleStatus.textContent = e.message || String(e);
				scheduleStatus.style.color = '#d9534f';
			});
		};

		loadSchedule();

		ui.showModal(_('Manage project') + ': ' + project.name, [
			E('p', { 'style': 'opacity:0.8;' },
				[ _('Rename the project directory and its Compose project name. Stop and remove its containers first.') ]),
			E('div', { 'style': 'display:flex;gap:6px;align-items:center;flex-wrap:wrap;margin:8px 0;' }, [
				E('label', {}, [ _('New name') + ':' ]),
				renameInput,
				E('button', { 'class': 'cbi-button cbi-button-action', 'click': doRename }, [ _('Rename') ])
			]),
			E('div', { 'style': 'display:flex;gap:6px;align-items:center;flex-wrap:wrap;margin:8px 0;' }, [
				E('label', {}, [ _('Clone as') + ':' ]),
				cloneInput,
				E('button', { 'class': 'cbi-button', 'click': doClone }, [ _('Clone') ])
			]),
			E('hr'),
			E('h4', {}, [ _('Scheduled updates') ]),
			E('label', { 'style': 'display:block;margin:4px 0;' },
				[ scheduleEnabled, ' ', _('Enable scheduled updates') ]),
			E('div', { 'style': 'display:flex;gap:6px;align-items:center;flex-wrap:wrap;margin:4px 0;' }, [
				E('label', {}, [ _('Interval (hours)') + ':' ]),
				scheduleInterval
			]),
			E('div', { 'style': 'display:flex;gap:6px;align-items:center;flex-wrap:wrap;margin:4px 0;' }, [
				E('label', {}, [ _('Profiles') + ':' ]),
				scheduleProfiles,
				E('button', { 'class': 'cbi-button cbi-button-action', 'click': saveSchedule }, [ _('Save schedule') ])
			]),
			scheduleStatus,
			status,
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'cbi-button cbi-button-neutral', 'click': ui.hideModal }, [ _('Close') ])
			])
		]);
	},

	openDetails(project) {
		const view = this;
		const body = E('div', {}, [ E('p', {}, _('Loading…')) ]);
		const status = E('p', { 'style': 'margin:6px 0;' }, '');
		const termCommand = E('select', { 'class': 'cbi-input-select' }, [
			E('option', { 'value': '/bin/sh' }, [ '/bin/sh' ]),
			E('option', { 'value': '/bin/ash' }, [ '/bin/ash' ]),
			E('option', { 'value': '/bin/bash' }, [ '/bin/bash' ])
		]);
		const termPort = E('input', {
			'class': 'cbi-input-text',
			'type': 'number',
			'value': '7682',
			'style': 'width:6em;'
		});
		const termFrame = E('iframe', {
			'id': 'compose-ttyd-frame',
			'style': 'width:100%;height:320px;border:1px solid #ccc;display:block;'
		});
		const termPanel = E('div', { 'style': 'display:none;margin-top:8px;' }, [
			E('div', { 'style': 'display:flex;gap:6px;align-items:center;flex-wrap:wrap;margin-bottom:4px;' }, [
				E('label', {}, [ _('Shell') + ':' ]),
				termCommand,
				E('label', {}, [ _('Port') + ':' ]),
				termPort
			]),
			termFrame
		]);

		const setStatus = (text, color) => {
			status.textContent = text || '';
			status.style.color = color || '';
		};

		const openTerminal = (service) => {
			const target = (service.containers || []).find((c) => c.state === 'running');

			if (!target) {
				setStatus(_('This service has no running container.'), '#d9534f');
				return;
			}

			const port = parseInt(termPort.value || '7682');

			dm2.container_ttyd_start({
				id: target.id,
				cmd: termCommand.value,
				port: port,
				uid: ''
			}).then((res) => {
				if (res?.code >= 300) {
					setStatus(res?.body?.error || res?.body?.message || _('Failed to start the terminal'), '#d9534f');
					return;
				}

				const protocol = window.location.protocol === 'https:' ? 'https' : 'http';

				termPanel.style.display = '';
				setTimeout(() => {
					termFrame.src = `${protocol}://${window.location.hostname}:${port}`;
				}, 800);
				setStatus(_('Terminal connected.'));
			}).catch((e) => {
				setStatus(e.message || String(e), '#d9534f');
			});
		};

		const runService = (service, action) => {
			if (action === 'kill' &&
			    !window.confirm(_('Kill all containers of service "%s"?').format(service)))
				return;

			setStatus(_('Running…'));

			dc.serviceAction({ project: project.name, service: service, action: action }).then((res) => {
				if (res?.code !== 200) {
					setStatus(res?.body?.output || res?.body?.message || _('Operation failed'), '#d9534f');
					return;
				}

				setStatus(_('Done.'), '#2ecc71');
				refresh();
			}).catch((e) => setStatus(e.message || String(e), '#d9534f'));
		};

		const scaleService = (service, input) => {
			const count = parseInt(input.value);

			if (isNaN(count) || count < 0 || count > 100) {
				setStatus(_('Replica count must be between 0 and 100.'), '#d9534f');
				return;
			}

			const options = { scale: {} };

			options.scale[service.name] = count;

			dc.jobStart({
				project: project.name,
				action: 'scale',
				options: options,
				services: []
			}).then((res) => {
				if (res?.code !== 200) {
					setStatus(res?.body?.message || _('Unable to scale the service'), '#d9534f');
					return;
				}

				ui.hideModal();
				view.openJobOutput(res.body.job, res.body.title);
				view.refresh();
			}).catch((e) => setStatus(e.message || String(e), '#d9534f'));
		};

		const serviceLogs = (service) => {
			dc.jobStart({
				project: project.name,
				action: 'logs',
				options: { tail: 200 },
				services: [ service.name ]
			}).then((res) => {
				if (res?.code !== 200) {
					setStatus(res?.body?.message || _('Unable to open the logs'), '#d9534f');
					return;
				}

				ui.hideModal();
				view.openJobOutput(res.body.job, res.body.title);
			}).catch((e) => setStatus(e.message || String(e), '#d9534f'));
		};

		const watchProject = () => {
			if (!window.confirm(_('Start Compose watch? It runs until you stop the job and blocks other jobs of this project.')))
				return;

			dc.jobStart({
				project: project.name,
				action: 'watch',
				options: {},
				services: []
			}).then((res) => {
				if (res?.code !== 200) {
					setStatus(res?.body?.message || _('Unable to start watch'), '#d9534f');
					return;
				}

				ui.hideModal();
				view.openJobOutput(res.body.job, res.body.title);
			}).catch((e) => setStatus(e.message || String(e), '#d9534f'));
		};

		const publishProject = () => {
			const repository = window.prompt(_('Repository (registry/name[:tag])'));

			if (!repository)
				return;

			if (!window.confirm(_('Publish this project to %s? Registry credentials must already be configured with docker login.').format(repository)))
				return;

			dc.jobStart({
				project: project.name,
				action: 'publish',
				options: { repository: repository },
				services: []
			}).then((res) => {
				if (res?.code !== 200) {
					setStatus(res?.body?.message || _('Unable to publish the project'), '#d9534f');
					return;
				}

				ui.hideModal();
				view.openJobOutput(res.body.job, res.body.title);
			}).catch((e) => setStatus(e.message || String(e), '#d9534f'));
		};

		const refresh = () => {
			setStatus(_('Loading…'));
			dc.projectDetail({ project: project.name }).then((res) => {
				if (res?.code !== 200) {
					body.innerHTML = '';
					body.appendChild(E('p', {}, [ res?.body?.message || _('Unable to load the project details') ]));
					return;
				}

				const detail = res.body;
				body.innerHTML = '';

				if (!(detail.services || []).length) {
					body.appendChild(E('p', { 'style': 'opacity:0.7;' },
						[ _('No services found. Start the project or check its Compose file.') ]));
				}

				for (const service of detail.services || []) {
					const total = service.total || 0;
					const running = service.running || 0;
					const first = (service.containers || [])[0] || {};
					const replicaInput = E('input', {
						'class': 'cbi-input-text',
						'type': 'number',
						'min': 0,
						'max': 100,
						'value': String(total || 1),
						'style': 'width:4.5em;'
					});

					const rowButtons = [
						E('button', { 'class': 'cbi-button cbi-button-positive',
							'click': () => runService(service.name, 'start') }, [ _('Start') ]),
						E('button', { 'class': 'cbi-button',
							'click': () => runService(service.name, 'stop') }, [ _('Stop') ]),
						E('button', { 'class': 'cbi-button',
							'click': () => runService(service.name, 'restart') }, [ _('Restart') ]),
						E('button', { 'class': 'cbi-button',
							'click': () => runService(service.name, 'pause') }, [ _('Pause') ]),
						E('button', { 'class': 'cbi-button',
							'click': () => runService(service.name, 'unpause') }, [ _('Unpause') ]),
						E('button', { 'class': 'cbi-button cbi-button-negative',
							'click': () => runService(service.name, 'kill') }, [ _('Kill') ]),
						replicaInput,
						E('button', { 'class': 'cbi-button cbi-button-action',
							'click': () => scaleService(service, replicaInput) }, [ _('Scale') ]),
						E('button', { 'class': 'cbi-button',
							'disabled': running ? null : true,
							'click': () => openTerminal(service) }, [ _('Terminal') ]),
						E('button', { 'class': 'cbi-button',
							'click': () => serviceLogs(service) }, [ _('Logs') ])
					];

					body.appendChild(E('div', {
						'style': 'border-top:1px solid #ddd;padding:6px 0;'
					}, [
						E('div', { 'style': 'display:flex;gap:10px;align-items:center;flex-wrap:wrap;' }, [
							E('strong', {}, [ service.name ]),
							E('span', {}, [ `${running}/${total}` ]),
							service.health ? E('span', { 'style': 'color:#d9534f;' }, [ service.health ]) : ''
						]),
						E('div', {
							'style': 'font-family:monospace;font-size:0.85em;opacity:0.8;margin:2px 0;'
						}, [ first.ports || first.status || '' ]),
						first.stats ? E('div', { 'style': 'font-size:0.85em;opacity:0.8;' },
							[ `CPU ${first.stats.cpu || '-'} · Mem ${first.stats.memory || '-'} (${first.stats.memory_percent || '-'})` ]) : '',
						E('div', { 'style': 'display:flex;gap:4px;flex-wrap:wrap;' }, rowButtons)
					]));
				}

				const resources = detail.resources || {};
				const parts = [];

				for (const key of [ 'volumes', 'networks', 'secrets', 'configs' ]) {
					if ((resources[key] || []).length)
						parts.push(`${key}: ${resources[key].join(', ')}`);
				}

				body.appendChild(E('p', { 'style': 'opacity:0.8;font-size:0.9em;margin-top:8px;' },
					[ parts.length ? parts.join(' · ') : _('No named resources.') ]));

				const declaredProfiles = detail.profiles || [];
				const profilesInput = E('input', {
					'class': 'cbi-input-text',
					'placeholder': 'web,debug',
					'style': 'width:12em;'
				});

				const runWithProfiles = (action) => {
					const list = (profilesInput.value || '')
						.split(',').map((p) => p.trim()).filter((p) => p !== '');

					view.runJob(project, action, { remove_orphans: true, profiles: list },
						action === 'up' ? _('Up project') : _('Update project'));
				};

				body.appendChild(E('div', { 'style': 'margin-top:8px;font-size:0.9em;' }, [
					E('strong', {}, [ _('Profiles') + ': ' ]),
					E('span', {}, [ declaredProfiles.length ? declaredProfiles.join(', ') : _('None') ])
				]));

				if (project.writable) {
					body.appendChild(E('div', { 'style': 'margin-top:6px;' }, [
						profilesInput,
						' ',
						E('button', { 'class': 'cbi-button', 'click': () => runWithProfiles('up') },
							[ _('Up with profiles') ]),
						' ',
						E('button', { 'class': 'cbi-button', 'click': () => runWithProfiles('update') },
							[ _('Update with profiles') ])
					]));
				}

				body.appendChild(termPanel);

				if (view.compose_info?.watch_supported && project.writable) {
					body.appendChild(E('div', { 'style': 'margin-top:8px;' }, [
						E('button', { 'class': 'cbi-button', 'click': watchProject }, [ _('Start watch') ])
					]));
				}

				if (view.compose_info?.publish_supported && project.writable) {
					body.appendChild(E('div', { 'style': 'margin-top:8px;' }, [
						E('button', { 'class': 'cbi-button', 'click': () => publishProject() }, [ _('Publish') ])
					]));
				}

				setStatus(detail.daemon_ok === false
					? (detail.error || _('The Docker daemon is not reachable.'))
					: '');
			}).catch((e) => {
				setStatus(e.message || String(e), '#d9534f');
			});
		};

		ui.showModal(_('Project details') + ': ' + project.name, [
			status,
			body,
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'cbi-button', 'click': refresh }, [ _('Refresh') ]),
				' ',
				E('button', { 'class': 'cbi-button cbi-button-neutral', 'click': ui.hideModal }, [ _('Close') ])
			])
		]);

		refresh();
	},

	openDelete(project) {
		const view = this;
		const volumes = E('input', { 'type': 'checkbox' });
		const images = E('input', { 'type': 'checkbox' });
		const keep = E('input', { 'type': 'checkbox' });
		const status = E('p', { 'style': 'margin:6px 0;' }, '');
		const confirmBtn = E('button', { 'class': 'cbi-button cbi-button-negative', 'click': () => doDelete() },
			[ _('Delete') ]);

		keep.addEventListener('change', () => {
			confirmBtn.textContent = keep.checked ? _('Stop') : _('Delete');
		});

		const doDelete = () => {
			const question = keep.checked
				? _('Stop containers of project "%s" and keep its files?').format(project.name)
				: _('Delete project "%s"? This cannot be undone.').format(project.name);

			if (!window.confirm(question))
				return;

			status.textContent = _('Deleting…');

			dc.projectDelete({
				project: project.name,
				remove_volumes: volumes.checked,
				remove_images: images.checked,
				keep_files: keep.checked
			}).then((res) => {
				if (res?.code !== 200) {
					status.textContent = res?.body?.message || _('Unable to delete the project');
					status.style.color = '#d9534f';
					return;
				}

				ui.hideModal();
				view.openJobOutput(res.body.job, res.body.title);
				view.refresh();
			}).catch((e) => {
				status.textContent = e.message || String(e);
				status.style.color = '#d9534f';
			});
		};

		ui.showModal(_('Delete project') + ': ' + project.name, [
			E('p', {}, [ _('The project is stopped, its containers are removed and its directory is deleted.') ]),
			E('label', { 'style': 'display:block;margin:4px 0;' }, [ keep, ' ', _('Keep project files') ]),
			E('p', { 'style': 'opacity:0.7;font-size:0.9em;margin:2px 0 6px 1.5em;' },
				[ _('When checked, only containers are removed; the project directory and files are kept.') ]),
			E('label', { 'style': 'display:block;margin:4px 0;' }, [ volumes, ' ', _('Also remove named volumes') ]),
			E('label', { 'style': 'display:block;margin:4px 0;' }, [ images, ' ', _('Also remove local images') ]),
			status,
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'cbi-button cbi-button-neutral', 'click': ui.hideModal }, [ _('Cancel') ]),
				' ',
				confirmBtn
			])
		]);
	},

	openImportUrl() {
		const view = this;
		const url = E('input', {
			'class': 'cbi-input-text',
			'placeholder': 'https://example.com/compose.yaml',
			'style': 'width:100%;'
		});
		const name = E('input', { 'class': 'cbi-input-text', 'style': 'width:100%;' });
		const type = E('select', { 'class': 'cbi-input-select', 'style': 'width:100%;' }, [
			E('option', { 'value': 'url' }, [ _('Compose file URL') ]),
			E('option', { 'value': 'git' }, [ _('Git repository') ])
		]);
		const status = E('p', { 'style': 'margin:6px 0;' }, '');

		const doImport = () => {
			const source = (url.value || '').trim();
			const projectName = (name.value || '').trim();

			status.textContent = _('Importing…');
			status.style.color = '';

			if (type.value === 'git') {
				dc.importGit({ url: source, name: projectName }).then((res) => {
					if (res?.code !== 200) {
						status.textContent = res?.body?.message || _('Unable to import the repository');
						status.style.color = '#d9534f';
						return;
					}

					ui.hideModal();
					view.openJobOutput(res.body.job, res.body.title);
					view.refresh();
				}).catch((e) => {
					status.textContent = e.message || String(e);
					status.style.color = '#d9534f';
				});
			}
			else {
				dc.importUrl({ url: source, name: projectName }).then((res) => {
					if (res?.code !== 200) {
						status.textContent = res?.body?.message || _('Unable to import the Compose file');
						status.style.color = '#d9534f';
						return;
					}

					ui.hideModal();
					view.showNotification(_('Project imported'), _('OK'), 3000, 'success');
					view.refresh();
				}).catch((e) => {
					status.textContent = e.message || String(e);
					status.style.color = '#d9534f';
				});
			}
		};

		ui.showModal(_('Import URL / Git'), [
			E('div', { 'style': 'margin:8px 0;' }, [
				E('label', { 'style': 'display:block;margin-bottom:4px;' }, [ _('Source type') ]),
				type
			]),
			E('div', { 'style': 'margin:8px 0;' }, [
				E('label', { 'style': 'display:block;margin-bottom:4px;' }, [ _('URL') ]),
				url
			]),
			E('div', { 'style': 'margin:8px 0;' }, [
				E('label', { 'style': 'display:block;margin-bottom:4px;' }, [ _('Project name (optional)') ]),
				name
			]),
			E('p', { 'style': 'opacity:0.8;font-size:0.9em;' },
				[ _('A Compose URL is downloaded immediately. Git repositories are cloned in a background job (http(s) or git:// only).') ]),
			status,
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'cbi-button cbi-button-neutral', 'click': ui.hideModal }, [ _('Cancel') ]),
				' ',
				E('button', { 'class': 'cbi-button cbi-button-positive', 'click': doImport }, [ _('Import') ])
			])
		]);
	},

	openCreateProject() {
		const view = this;
		const name = E('input', {
			'class': 'cbi-input-text',
			'placeholder': _('my-stack'),
			'style': 'width:100%;'
		});
		const template = E('select', { 'class': 'cbi-input-select', 'style': 'width:100%;' });
		const templateInfo = E('p', { 'style': 'opacity:0.8;font-size:0.9em;margin:4px 0;' }, '');
		const status = E('p', { 'style': 'margin:6px 0;' }, '');
		let templates = [];

		const selectedTemplate = () => templates.find((t) => t.id === template.value) || null;

		const updateInfo = () => {
			const selected = selectedTemplate();

			templateInfo.textContent = selected ? (selected.description || '') : '';
		};

		dc.templates().then((res) => {
			if (res?.code !== 200)
				return;

			templates = res.body.templates || [];

			for (const entry of templates)
				template.appendChild(E('option', { 'value': entry.id }, [ entry.title ]));

			updateInfo();
		}).catch(() => {});

		template.addEventListener('change', updateInfo);

		const create = () => {
			const selected = selectedTemplate();

			dc.projectCreate({
				name: (name.value || '').trim(),
				content: selected ? selected.compose : '',
				env: selected ? selected.env : ''
			}).then((res) => {
				if (res?.code !== 200) {
					status.textContent = res?.body?.message || _('Unable to create the project');
					status.style.color = '#d9534f';
					return;
				}

				ui.hideModal();
				view.showNotification(_('Project created'), _('OK'), 3000, 'success');
				view.refresh();
			}).catch((e) => {
				status.textContent = e.message || String(e);
				status.style.color = '#d9534f';
			});
		};

		ui.showModal(_('New project'), [
			E('p', {}, [ _('A project directory with a starter compose.yaml is created below the first configured root.') ]),
			E('div', { 'style': 'margin:8px 0;' }, [
				E('label', { 'style': 'display:block;margin-bottom:4px;' }, [ _('Template') ]),
				template,
				templateInfo
			]),
			E('div', { 'style': 'margin:8px 0;' }, [
				E('label', { 'style': 'display:block;margin-bottom:4px;' }, [ _('Project name') ]),
				name
			]),
			status,
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'cbi-button cbi-button-neutral', 'click': ui.hideModal }, [ _('Cancel') ]),
				' ',
				E('button', { 'class': 'cbi-button cbi-button-positive', 'click': create }, [ _('Create') ])
			])
		]);
	},

	openImportProject() {
		const view = this;
		const path = E('input', {
			'class': 'cbi-input-text',
			'placeholder': '/mnt/usb/my-stack',
			'style': 'width:100%;'
		});
		const name = E('input', { 'class': 'cbi-input-text', 'style': 'width:100%;' });
		const mode = E('select', { 'class': 'cbi-input-select', 'style': 'width:100%;' }, [
			E('option', { 'value': 'copy' }, [ _('Copy into the project root') ]),
			E('option', { 'value': 'adopt' }, [ _('Adopt in place (no copy)') ])
		]);
		const status = E('p', { 'style': 'margin:6px 0;' }, '');

		const doImport = () => {
			dc.projectImport({
				path: (path.value || '').trim(),
				name: (name.value || '').trim(),
				mode: mode.value
			}).then((res) => {
				if (res?.code !== 200) {
					status.textContent = res?.body?.message || _('Unable to import the project');
					status.style.color = '#d9534f';
					return;
				}

				ui.hideModal();
				view.showNotification(_('Project imported'), _('OK'), 3000, 'success');
				view.refresh();
			}).catch((e) => {
				status.textContent = e.message || String(e);
				status.style.color = '#d9534f';
			});
		};

		ui.showModal(_('Import directory'), [
			E('p', {}, [ _('Copy mode copies the whole directory (except .git, node_modules and .dockerman). Adopt mode adds it as a managed root without copying.') ]),
			E('div', { 'style': 'margin:8px 0;' }, [
				E('label', { 'style': 'display:block;margin-bottom:4px;' }, [ _('Source directory') ]),
				path
			]),
			E('div', { 'style': 'margin:8px 0;' }, [
				E('label', { 'style': 'display:block;margin-bottom:4px;' }, [ _('Mode') ]),
				mode
			]),
			E('div', { 'style': 'margin:8px 0;' }, [
				E('label', { 'style': 'display:block;margin-bottom:4px;' }, [ _('Project name (optional)') ]),
				name
			]),
			status,
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'cbi-button cbi-button-neutral', 'click': ui.hideModal }, [ _('Cancel') ]),
				' ',
				E('button', { 'class': 'cbi-button cbi-button-positive', 'click': doImport }, [ _('Import') ])
			])
		]);
	},

	openRunConvert() {
		const view = this;
		const command = E('textarea', {
			'style': 'width:100%;height:8em;font-family:monospace;font-size:0.9em;',
			'spellcheck': 'false'
		});

		command.value = 'docker run -d --name web -p 8080:80 -e TZ=Asia/Shanghai nginx:alpine';

		const preview = E('pre', {
			'style': 'display:none;max-height:30vh;overflow:auto;white-space:pre-wrap;background:#f5f5f5;padding:8px;'
		});
		const name = E('input', { 'class': 'cbi-input-text', 'style': 'width:100%;' });
		const status = E('p', { 'style': 'margin:6px 0;' }, '');
		const container = E('input', {
			'class': 'cbi-input-text',
			'placeholder': _('Container name or id'),
			'style': 'width:16em;'
		});
		let yaml = '';

		const fromContainer = () => {
			const value = (container.value || '').trim();

			status.textContent = _('Generating…');
			status.style.color = '';

			dc.alphaGenerate({ container: value }).then((res) => {
				if (res?.code !== 200) {
					status.textContent = res?.body?.message || res?.body?.output || _('Unable to generate the Compose file');
					status.style.color = '#d9534f';
					return;
				}

				yaml = res.body.output || '';
				preview.style.display = '';
				preview.textContent = yaml;

				if (!(name.value || '').trim())
					name.value = value.toLowerCase().replace(/[^a-z0-9_-]+/g, '-').replace(/^[^a-z0-9]+/, '') || 'app';

				status.textContent = _('Generated from container %s.').format(value);
				status.style.color = '#2ecc71';
			}).catch((e) => {
				status.textContent = e.message || String(e);
				status.style.color = '#d9534f';
			});
		};

		const convert = () => {
			return dc.runConvert({ command: command.value || '' }).then((res) => {
				if (res?.code !== 200) {
					status.textContent = res?.body?.message || _('Unable to convert the command');
					status.style.color = '#d9534f';
					return null;
				}

				yaml = res.body.yaml || '';
				preview.style.display = '';
				preview.textContent = yaml;

				if (!(name.value || '').trim())
					name.value = res.body.name || '';

				status.textContent = (res.body.warnings || []).join('\n');
				status.style.color = status.textContent ? '#f39c12' : '#2ecc71';

				if (!status.textContent)
					status.textContent = _('Converted successfully.');

				return res.body;
			}).catch((e) => {
				status.textContent = e.message || String(e);
				status.style.color = '#d9534f';
				return null;
			});
		};

		const create = () => {
			const promise = yaml ? Promise.resolve({ yaml: yaml }) : convert();

			promise.then((result) => {
				if (!result)
					return;

				const projectName = (name.value || '').trim();

				dc.projectCreate({ name: projectName, content: result.yaml, env: '' }).then((res) => {
					if (res?.code !== 200) {
						status.textContent = res?.body?.message || _('Unable to create the project');
						status.style.color = '#d9534f';
						return;
					}

					ui.hideModal();
					view.showNotification(_('Project created'), _('OK'), 3000, 'success');
					view.refresh();
				}).catch((e) => {
					status.textContent = e.message || String(e);
					status.style.color = '#d9534f';
				});
			});
		};

		ui.showModal(_('Convert docker run'), [
			E('p', {}, [ _('Paste a docker run command. The generated Compose file can be reviewed before it is created.') ]),
			command,
			E('div', { 'style': 'display:flex;gap:6px;align-items:center;flex-wrap:wrap;margin:6px 0;' }, [
				container,
				E('button', { 'class': 'cbi-button', 'click': fromContainer }, [ _('From container') ])
			]),
			E('div', { 'style': 'display:flex;gap:6px;margin:8px 0;' }, [
				E('button', { 'class': 'cbi-button cbi-button-action', 'click': convert }, [ _('Convert') ])
			]),
			preview,
			E('div', { 'style': 'margin:8px 0;' }, [
				E('label', { 'style': 'display:block;margin-bottom:4px;' }, [ _('Project name') ]),
				name
			]),
			status,
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'cbi-button cbi-button-neutral', 'click': ui.hideModal }, [ _('Cancel') ]),
				' ',
				E('button', { 'class': 'cbi-button cbi-button-positive', 'click': create }, [ _('Create project') ])
			])
		]);
	},

	openJobOutput(job, title) {
		const view = this;
		let offset = 0;
		let timer = null;
		let buffer = '';
		let finished = false;

		const output = E('pre', {
			'style': 'max-height:50vh;min-height:120px;overflow:auto;white-space:pre-wrap;word-break:break-word;' +
				'background:#111;color:#eee;padding:10px;margin:0;font-size:0.9em;'
		}, '');
		const status = E('p', {}, _('Running…'));

		const appendLine = (line) => {
			if (!line)
				return;

			try {
				const msg = JSON.parse(line);
				const text = msg?.text || msg?.status || '';

				if (text) {
					let suffix = '';

					if (msg?.current != null && msg?.total)
						suffix = ` (${Math.round(msg.current * 100 / msg.total)}%)`;
					else if (msg?.percent != null)
						suffix = ` (${Math.round(msg.percent)}%)`;

					output.appendChild(document.createTextNode(text + suffix + '\n'));
					return;
				}
			}
			catch (e) {
			}

			output.appendChild(document.createTextNode(line + '\n'));
		};

		const consume = (data) => {
			if (!data)
				return;

			buffer += data;

			let idx;

			while ((idx = buffer.indexOf('\n')) >= 0) {
				const line = buffer.slice(0, idx);
				buffer = buffer.slice(idx + 1);
				appendLine(line);
			}

			output.scrollTop = output.scrollHeight;
		};

		const stopPolling = () => {
			if (timer) {
				clearInterval(timer);
				timer = null;
			}
		};

		const buttons = E('div', { 'class': 'right' }, [
			E('a', {
				'class': 'cbi-button',
				'href': dc.jobDownloadUrl(job)
			}, [ _('Download log') ]),
			' ',
			E('button', {
				'class': 'cbi-button cbi-button-negative',
				'click': () => {
					stopPolling();
					view.confirm(_('Stop job'), _('Stop this job?'))
						.then((ok) => {
							if (!ok) {
								startPolling();
								return;
							}

							dc.jobStop({ job: job }).then(() => view.refresh()).catch(() => {});
							ui.hideModal();
						});
				}
			}, [ _('Stop') ]),
			' ',
			E('button', {
				'class': 'cbi-button cbi-button-neutral',
				'click': () => {
					stopPolling();
					ui.hideModal();
					view.refresh();
				}
			}, [ _('Run in background') ])
		]);

		const tick = () => {
			dc.jobLog(job, offset).then((res) => {
				offset = res.offset;
				consume(res.data);

				if (!res.running) {
					finished = true;
					stopPolling();

					if (buffer.length) {
						appendLine(buffer);
						buffer = '';
					}

					if (res.exit === 0) {
						status.textContent = _('Finished successfully');
						status.style.color = '#2ecc71';
					}
					else if (res.exit == null) {
						status.textContent = _('Stopped');
						status.style.color = '#f39c12';
					}
					else {
						status.textContent = _('Finished with exit code %d').format(res.exit);
						status.style.color = '#d9534f';
					}

					view.refresh();
				}
			}).catch((e) => {
				status.textContent = e.message || String(e);
				status.style.color = '#d9534f';
				stopPolling();
			});
		};

		const startPolling = () => {
			if (finished)
				return;

			stopPolling();
			tick();
			timer = setInterval(tick, 1000);
		};

		ui.showModal(title, [
			status,
			output,
			E('p', { 'style': 'opacity:0.7;font-size:0.9em;' },
				[ _('The job continues in the background if you close this dialog.') ]),
			buttons
		]);

		startPolling();
	}
});
