'use strict';
'require form';
'require ui';
'require dockerman.common as dm2';

/*
Copyright 2026
Docker Compose project detail view for Luci
LICENSE: GPLv2.0
*/

const COMPOSE_FILE_RE = /^(docker-)?compose(\.override)?\.ya?ml$/;

return dm2.dv.extend({
	// LuCI already url-decodes the path segments, so no decoding here
	projectName() {
		const candidates = [ L.env?.requestpath, L.env?.dispatchpath ];

		for (const path of candidates) {
			if (Array.isArray(path) && path.length) {
				const name = path[path.length - 1];
				if (name) return name;
			}
		}

		const match = window.location.pathname.match(/\/compose\/([^/?#]+)/);

		return match ? match[1] : '';
	},

	load() {
		const name = this.projectName();
		this.name = name;

		if (!name) {
			return Promise.resolve({ error: _('No project given'), projects: null });
		}

		return dm2.compose_files({ name: name }).then((files) => {
			if (files?.error) {
				return dm2.compose_projects().catch(() => null).then((projects) => ({
					error: files.error,
					projects: projects,
				}));
			}

			const list = Array.isArray(files?.files) ? files.files : [];
			const preferred = list.find(f => COMPOSE_FILE_RE.test(f.name))?.name || list[0]?.name || '';

			this.currentFile = preferred;

			return Promise.all([
				Promise.resolve(files),
				dm2.compose_ps({ name: name, all: true }),
				dm2.compose_config({ name: name, mode: 'services' }),
				preferred ? dm2.compose_read({ name: name, file: preferred }) : Promise.resolve(null),
			]).then((data) => ({ data: data }));
		});
	},

	render(result) {
		const view = this;
		const name = this.name;

		if (result?.error || !result?.data) {
			return this.renderError(result?.error || _('Unknown error'), result?.projects);
		}

		const [files, ps, services, fileContent] = result.data;
		const file_list = Array.isArray(files?.files) ? files.files : [];
		const containers = Array.isArray(ps?.containers) ? ps.containers : [];
		const declared = Array.isArray(services?.items) ? services.items : [];

		const containerRows = containers.map((cont) => ({
			...cont,
			_container: cont,
			_service: cont?.Service || '',
			_ports: view.buildPublishers(cont?.Publishers),
			_state: view.wrapStatusText(cont?.State || '-', cont?.State, 'font-weight:600;'),
			_health: cont?.Health || '-',
			_exit: cont?.ExitCode ?? '-',
		}));

		const serviceRows = declared.map((service) => {
			const cont = containers.find(c => c?.Service === service);

			return {
				name: service,
				_service: service,
				_container: cont || null,
				_state: cont
					? view.wrapStatusText(cont.State || '-', cont.State, 'font-weight:600;')
					: E('span', { style: 'color:#888;' }, [_('not created')]),
			};
		});

		const m = new form.JSONMap({
				_overview: {},
				container: containerRows,
				service: serviceRows,
				_files: {},
			},
			_('Docker - Compose') + ` - ${name}`,
			`${_('Project directory')}: <code>${files?.path || ''}</code>` +
			(ps?.error ? `<br /><b>${_('Failed to list containers')}: ${ps.error}</b>` : '') +
			(services?.error ? `<br /><b>${_('Failed to read the compose configuration')}: ${services.error}</b>` : ''));

		m.submit = false;
		m.reset = false;

		let s, o;

		/* ---------------- overview ---------------- */

		s = m.section(form.NamedSection, '_overview', _('Project'), null);
		s.anonymous = true;
		s.addremove = false;
		s.nodescriptions = true;

		o = s.option(form.DummyValue, '_name', _('Name'));
		o.cfgvalue = () => name;

		o = s.option(form.DummyValue, '_path', _('Path'));
		o.cfgvalue = () => files?.path || '';

		o = s.option(form.DummyValue, '_state', _('Containers'));
		o.cfgvalue = () => {
			const running = containers.filter(c => c?.State === 'running').length;
			return `${_('Running')} ${running} / ${_('Total')} ${containers.length}`;
		};

		const job = (command, args, title) => () => view.runComposeJob(
			{ name: name, command: command, args: args },
			{ title: title, onDone: () => view.refreshPage() }
		);

		const cmd = (command, args, title) => () => view.runComposeCommand(
			{ name: name, command: command, args: args },
			{ title: title, onDone: () => view.refreshPage() }
		);

		o = s.option(form.Button, '_up', null);
		o.inputtitle = _('Up');
		o.inputstyle = 'positive';
		o.onclick = job('up', [ '-d', '--remove-orphans' ], _('Up'));

		o = s.option(form.Button, '_up_build', null);
		o.inputtitle = _('Up (build)');
		o.inputstyle = 'neutral';
		o.onclick = job('up', [ '-d', '--build', '--remove-orphans' ], _('Up (build)'));

		o = s.option(form.Button, '_restart', null);
		o.inputtitle = _('Restart');
		o.inputstyle = 'neutral';
		o.onclick = job('restart', [], _('Restart'));

		o = s.option(form.Button, '_stop', null);
		o.inputtitle = _('Stop');
		o.inputstyle = 'neutral';
		o.onclick = job('stop', [], _('Stop'));

		o = s.option(form.Button, '_start', null);
		o.inputtitle = _('Start');
		o.inputstyle = 'neutral';
		o.onclick = job('start', [], _('Start'));

		o = s.option(form.Button, '_pull', null);
		o.inputtitle = _('Pull');
		o.inputstyle = 'neutral';
		o.onclick = job('pull', [], _('Pull'));

		o = s.option(form.Button, '_build', null);
		o.inputtitle = _('Build');
		o.inputstyle = 'neutral';
		o.onclick = job('build', [], _('Build'));

		o = s.option(form.Button, '_down', null);
		o.inputtitle = _('Down');
		o.inputstyle = 'negative';
		o.onclick = job('down', [ '--remove-orphans' ], _('Down'));

		o = s.option(form.Button, '_down_volumes', null);
		o.inputtitle = _('Down (volumes)');
		o.inputstyle = 'negative important';
		o.onclick = job('down', [ '--volumes', '--remove-orphans' ], _('Down (volumes)'));

		o = s.option(form.Button, '_logs', null);
		o.inputtitle = _('Logs');
		o.inputstyle = 'neutral';
		o.onclick = cmd('logs', [ '--no-color', '--tail', '500' ], _('Logs'));

		o = s.option(form.Button, '_validate', null);
		o.inputtitle = _('Validate');
		o.inputstyle = 'neutral';
		o.onclick = cmd('config', [ '--quiet' ], _('Validate'));

		o = s.option(form.Button, '_config', null);
		o.inputtitle = _('Resolved configuration');
		o.inputstyle = 'neutral';
		o.onclick = cmd('config', [ '--format', 'json' ], _('Resolved configuration'));

		o = s.option(form.Button, '_refresh', null);
		o.inputtitle = _('Refresh');
		o.inputstyle = 'neutral';
		o.onclick = L.bind(() => view.refreshPage(), this);

		/* ---------------- containers ---------------- */

		s = m.section(form.TableSection, 'container', _('Containers'), null);
		s.anonymous = true;
		s.nodescriptions = true;
		s.addremove = false;
		s.sortable = true;
		s.footer = [`${_('Total')} ${containerRows.length}`];

		o = s.option(form.DummyValue, 'Service', _('Service'));
		o = s.option(form.DummyValue, 'Name', _('Name'));
		o.cfgvalue = function(sid) {
			const row = this.map.data.data[sid];
			const cont = row?._container;

			if (!cont?.ID)
				return row?.Name || '-';

			return E('a', {
				href: `${view.dockerman_url}/container/${cont.ID}`,
				title: cont.ID,
			}, [cont.Name || cont.ID.substring(0, 12)]);
		};

		o = s.option(form.DummyValue, '_state', _('State'));
		o = s.option(form.DummyValue, '_health', _('Health'));
		o = s.option(form.DummyValue, '_exit', _('Exit code'));
		o = s.option(form.DummyValue, '_ports', _('Ports'));
		o = s.option(form.DummyValue, 'Command', _('Command'));

		s.renderRowActions = function(sid) {
			const row = this.map.data.data[sid];
			const service = row?._service;

			if (!service)
				return E('td', { 'class': 'td middle cbi-section-actions' }, E('div', []));

			return view.buildServiceActions(service, true);
		};

		/* ---------------- declared services ---------------- */

		s = m.section(form.TableSection, 'service', _('Services declared in the compose file'), null);
		s.anonymous = true;
		s.nodescriptions = true;
		s.addremove = false;
		s.sortable = true;
		s.footer = [`${_('Total')} ${serviceRows.length}`];

		s.option(form.DummyValue, 'name', _('Service'));
		s.option(form.DummyValue, '_state', _('State'));

		s.renderRowActions = function(sid) {
			const row = this.map.data.data[sid];
			const service = row?._service;

			if (!service)
				return E('td', { 'class': 'td middle cbi-section-actions' }, E('div', []));

			return view.buildServiceActions(service, false);
		};

		/* ---------------- files / editor ---------------- */

		s = m.section(form.NamedSection, '_files', _('Compose files'), null);
		s.anonymous = true;
		s.addremove = false;
		s.nodescriptions = true;

		o = s.option(form.DummyValue, '_editor', _('Editor'));
		o.cfgvalue = () => view.buildEditor(file_list, fileContent);

		this.insertOutputFrame(s, m);

		return m.render();
	},

	renderError(error, projects) {
		const baseDir = projects?.dir || '';
		const list = Array.isArray(projects?.projects) ? projects.projects : [];

		return E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, [_('Docker - Compose')]),
			E('div', { 'class': 'alert-message warning' }, [
				E('p', {}, [`${_('The project could not be opened')}: ${this.name || '-'}`]),
				E('p', {}, [E('code', {}, [String(error)])]),
				baseDir ? E('p', {}, [`${_('Compose directory')}: `, E('code', {}, [baseDir])]) : '',
			]),
			E('div', {}, [
				E('a', {
					'class': 'cbi-button cbi-button-neutral',
					'href': `${this.dockerman_url}/compose`,
				}, [_('Back to compose projects')]),
			]),
			list.length ? E('div', { 'style': 'margin-top: 1em;' }, [
				E('h3', {}, [_('Available projects')]),
				E('ul', {}, list.map((project) => E('li', {}, [
					E('a', {
						href: `${this.dockerman_url}/compose/${encodeURIComponent(project.name)}`,
					}, [project.name]),
					E('span', { style: 'color:#888;' }, [` — ${project.path}`]),
				]))),
			]) : '',
		]);
	},

	buildPublishers(publishers) {
		if (!Array.isArray(publishers) || !publishers.length)
			return '-';

		return E('div', {}, publishers.map((p) => {
			const url = p?.URL || '';
			const pub = p?.PublishedPort;
			const target = p?.TargetPort;
			const proto = p?.Protocol || 'tcp';

			let label;
			if (pub && url) label = `${url}:${pub}->${target}/${proto}`;
			else if (pub) label = `${pub}->${target}/${proto}`;
			else label = `${target}/${proto}`;

			if (proto === 'tcp' && pub) {
				const host = (!url || url === '0.0.0.0' || url === '::') ? window.location.hostname : url;

				return E('div', {}, [
					E('a', {
						href: `http://${host}:${pub}`,
						target: '_blank',
						rel: 'noopener noreferrer',
						title: _('Open in browser'),
					}, [label]),
				]);
			}

			return E('div', {}, [label]);
		}));
	},

	buildServiceActions(service, isContainerRow) {
		const view = this;
		const name = this.name;

		const job = (command, args, title) => () => view.runComposeJob(
			{ name: name, command: command, args: [ ...args, service ] },
			{ title: `${title} (${service})`, onDone: () => view.refreshPage() }
		);

		const btns = [
			E('button', {
				'class': 'cbi-button cbi-button-positive start',
				'title': _('Start this service'),
				'click': job('up', [ '-d', '--no-deps' ], _('Up'))
			}, [_('Up')]),

			E('button', {
				'class': 'cbi-button cbi-button-neutral restart',
				'title': _('Restart this service'),
				'click': job('restart', [], _('Restart'))
			}, [_('Restart')]),

			E('button', {
				'class': 'cbi-button cbi-button-neutral stop',
				'title': _('Stop this service'),
				'click': job('stop', [], _('Stop'))
			}, [_('Stop')]),

			E('button', {
				'class': 'cbi-button cbi-button-neutral',
				'title': _('Start this service'),
				'click': job('start', [], _('Start'))
			}, [_('Start')]),

			E('button', {
				'class': 'cbi-button view',
				'title': _('Show the logs of this service'),
				'click': () => view.runComposeCommand(
					{ name: name, command: 'logs', args: [ '--no-color', '--tail', '500', service ] },
					{ title: `${_('Logs')} (${service})`, showSuccess: false }
				)
			}, [_('Logs')]),
		];

		return E('td', { 'class': 'td middle cbi-section-actions' }, E('div', btns));
	},

	buildEditor(file_list, fileContent) {
		const view = this;
		const name = this.name;
		let currentFile = this.currentFile || '';

		let textarea, fileSelect;

		const loadFile = (file) => {
			currentFile = file;
			view.currentFile = file;

			if (!file) {
				textarea.value = '';
				return Promise.resolve();
			}

			return dm2.compose_read({ name: name, file: file }).then((res) => {
				if (res?.error) {
					view.showNotification(_('Compose file'), res.error, 7000, 'error');
					textarea.value = '';
					return;
				}

				textarea.value = res.content ?? '';
			});
		};

		const saveFile = () => {
			if (!currentFile) {
				view.showNotification(_('Compose file'), _('Please specify a path'), 5000, 'error');
				return;
			}

			return dm2.compose_write({
				name: name,
				file: currentFile,
				content: textarea.value,
			}).then((res) => {
				if (res?.error) {
					view.showNotification(_('Compose file'), res.error, 7000, 'error');
					return;
				}

				view.showNotification(_('Compose file'), _('Saved'), 4000, 'success');
			});
		};

		fileSelect = E('select', { 'class': 'cbi-input-select' },
			file_list.map(f => E('option', {
				value: f.name,
				selected: f.name === currentFile ? true : null,
			}, [f.name])));

		fileSelect.addEventListener('change', () => loadFile(fileSelect.value));

		textarea = E('textarea', {
			'class': 'cbi-input-textarea',
			'rows': 25,
			'style': 'width: 100%; font-family: monospace;',
			'spellcheck': 'false',
		}, fileContent?.content ?? '');

		const newFileInput = E('input', {
			'type': 'text',
			'class': 'cbi-input-text',
			'placeholder': 'compose.override.yaml',
		});

		return E('div', {}, [
			E('div', { 'style': 'margin-bottom: 8px;' }, [
				E('label', {}, [_('File') + ' ']),
				fileSelect,
				' ',
				E('button', {
					'class': 'cbi-button cbi-button-positive',
					'click': ui.createHandlerFn(view, saveFile)
				}, [_('Save')]),
				' ',
				E('button', {
					'class': 'cbi-button cbi-button-neutral',
					'click': ui.createHandlerFn(view, () => loadFile(currentFile))
				}, [_('Reload')]),
			]),

			E('div', { 'style': 'margin-bottom: 8px;' }, [
				E('label', {}, [_('New file') + ' ']),
				newFileInput,
				' ',
				E('button', {
					'class': 'cbi-button cbi-button-neutral',
					'click': ui.createHandlerFn(view, () => {
						const file = newFileInput.value.trim();

						if (!file || file === '.' || file === '..' || /[\/\\]/.test(file)) {
							view.showNotification(_('Compose file'), _('Invalid file name'), 5000, 'error');
							return;
						}

						const option = E('option', { value: file, selected: true }, [file]);
						fileSelect.appendChild(option);
						newFileInput.value = '';

						return loadFile(file).then(() => {
							textarea.value = '';
						});
					})
				}, [_('Create')]),
			]),

			textarea,
		]);
	},

	refreshPage() {
		window.location.reload();
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null,
});
