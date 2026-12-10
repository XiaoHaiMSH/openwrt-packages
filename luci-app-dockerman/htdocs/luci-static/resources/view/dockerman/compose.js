'use strict';
'require form';
'require poll';
'require ui';
'require dockerman.common as dm2';

/*
Copyright 2026
Docker Compose manager for Luci
LICENSE: GPLv2.0
*/

const COMPOSE_TEMPLATES = {
	blank: {
		title: _('Empty project'),
		content: 'services:\n  app:\n    image: alpine:latest\n    command: [ "sleep", "infinity" ]\n    restart: unless-stopped\n',
	},
	nginx: {
		title: 'nginx',
		content: 'services:\n  web:\n    image: nginx:alpine\n    container_name: nginx\n    restart: unless-stopped\n    ports:\n      - "8080:80"\n    volumes:\n      - ./html:/usr/share/nginx/html:ro\n',
	},
	wordpress: {
		title: 'WordPress + MariaDB',
		content: 'services:\n  db:\n    image: mariadb:11\n    restart: unless-stopped\n    environment:\n      MARIADB_ROOT_PASSWORD: example\n      MARIADB_DATABASE: wordpress\n      MARIADB_USER: wordpress\n      MARIADB_PASSWORD: wordpress\n    volumes:\n      - db_data:/var/lib/mysql\n\n  wordpress:\n    image: wordpress:latest\n    restart: unless-stopped\n    depends_on:\n      - db\n    ports:\n      - "8080:80"\n    environment:\n      WORDPRESS_DB_HOST: db\n      WORDPRESS_DB_USER: wordpress\n      WORDPRESS_DB_PASSWORD: wordpress\n      WORDPRESS_DB_NAME: wordpress\n    volumes:\n      - wp_data:/var/www/html\n\nvolumes:\n  db_data:\n  wp_data:\n',
	},
};

return dm2.dv.extend({
	load() {
		return Promise.all([
			dm2.compose_projects(),
			dm2.compose_version(),
			dm2.container_list({ query: { all: true } }),
		]);
	},

	render([projects, version, containers]) {
		const view = this;

		if (projects?.error) {
			return E('div', {}, [ projects.error ]);
		}

		const baseDir = projects?.dir || '/etc/docker/compose';
		let project_list = Array.isArray(projects?.projects) ? projects.projects : [];
		let container_list = Array.isArray(containers?.body) ? containers.body : [];

		const m = new form.JSONMap({ project: [], _opts: {} },
			_('Docker - Compose'),
			_('Manage Docker Compose projects stored in %s.').replace('%s', `<code>${baseDir}</code>`) + '<br />' +
			(version?.available
				? `${_('Compose version')}: <code>${version.version || version.client}</code>`
				: `<b>${_('docker compose is not installed')}</b>`));

		m.submit = false;
		m.reset = false;

		let s, o;

		/* Compose container counters, keyed by compose project name */
		const countContainers = () => {
			const counts = {};

			for (const cont of container_list) {
				const project = cont?.Labels?.['com.docker.compose.project'];
				if (!project) continue;

				if (!counts[project])
					counts[project] = { total: 0, running: 0 };

				counts[project].total++;
				if (cont?.State === 'running')
					counts[project].running++;
			}

			return counts;
		};

		const buildRows = () => {
			const counts = countContainers();

			return project_list.map((project) => {
				const projectName = project?.runtime?.name || project.name;
				const count = counts[projectName] || { total: 0, running: 0 };
				const state = count.running > 0 ? 'running' : (count.total > 0 ? 'stopped' : 'unknown');

				const nameCell = E('div', {}, [
					E('a', {
						href: `${view.dockerman_url}/compose/${encodeURIComponent(project.name)}`,
						title: _('Open project'),
						style: 'font-weight:600;'
					}, [project.name]),
					project?.runtime?.name && project.runtime.name !== project.name
						? E('div', { style: 'font-size: 0.85em;' }, [`${_('Project name')}: ${project.runtime.name}`])
						: '',
				]);

				const statusCell = E('div', {}, [
					view.wrapStatusText(project?.runtime?.status || (count.total ? state : _('not created')), state, 'font-weight:600;'),
					E('div', { style: 'font-size: 0.85em;' }, [
						`${_('Running')} ${count.running} / ${_('Total')} ${count.total}`
					]),
				]);

				return {
					...project,
					_project: project,
					_name: nameCell,
					_files: (project.files || []).join(', ') || '-',
					_env: project.env ? _('yes') : _('no'),
					_status: statusCell,
				};
			});
		};

		let projSec = null;
		let pollPending = null;

		const refresh = () => {
			if (pollPending) return pollPending;

			pollPending = view.load().then(([projects2, version2, containers2]) => {
				project_list = Array.isArray(projects2?.projects) ? projects2.projects : [];
				container_list = Array.isArray(containers2?.body) ? containers2.body : [];

				m.data = new m.data.constructor({ project: buildRows(), _opts: {} });

				if (projSec)
					projSec.footer = [`${_('Total')} ${project_list.length}`];

				return m.render();
			}).catch((err) => { console.warn(err); }).finally(() => { pollPending = null; });

			return pollPending;
		};

		s = m.section(form.TableSection, '_opts', _('Compose projects'), null);
		s.addremove = false;
		s.anonymous = true;

		o = s.option(form.Button, '_new', null);
		o.inputtitle = `${dm2.ActionTypes['create'].i18n}`;
		o.inputstyle = 'positive';
		o.onclick = L.bind(() => view.handleNewProject(), this);

		o = s.option(form.Button, '_refresh', null);
		o.inputtitle = _('Refresh');
		o.inputstyle = 'neutral';
		o.onclick = L.bind(() => refresh(), this);

		projSec = m.section(form.TableSection, 'project');
		projSec.anonymous = true;
		projSec.nodescriptions = true;
		projSec.addremove = false;
		projSec.sortable = true;
		projSec.filterrow = true;
		projSec.footer = [`${_('Total')} ${project_list.length}`];

		projSec.option(form.DummyValue, '_name', _('Name'));
		projSec.option(form.DummyValue, 'path', _('Path'));
		projSec.option(form.DummyValue, '_files', _('Compose files'));
		projSec.option(form.DummyValue, '_env', _('.env'));
		projSec.option(form.DummyValue, '_status', _('Status'));

		projSec.renderRowActions = function(sid) {
			const row = this.map.data.data[sid];
			const project = row?._project;

			if (!project)
				return E('td', { 'class': 'td middle cbi-section-actions' }, E('div', []));

			const name = project.name;
			const job = (command, args, title) => () => view.runComposeJob(
				{ name: name, command: command, args: args },
				{ title: title, onDone: () => refresh() }
			);

			const btns = [
				E('button', {
					'class': 'cbi-button cbi-button-positive start',
					'title': _('Create and start the project containers'),
					'click': job('up', [ '-d', '--remove-orphans' ], _('Up'))
				}, [_('Up')]),

				E('button', {
					'class': 'cbi-button cbi-button-neutral',
					'title': _('Build images before starting'),
					'click': job('up', [ '-d', '--build', '--remove-orphans' ], _('Up (build)'))
				}, [_('Up (build)')]),

				E('button', {
					'class': 'cbi-button cbi-button-neutral restart',
					'title': _('Restart the project containers'),
					'click': job('restart', [], _('Restart'))
				}, [_('Restart')]),

				E('button', {
					'class': 'cbi-button cbi-button-neutral stop',
					'title': _('Stop the project containers'),
					'click': job('stop', [], _('Stop'))
				}, [_('Stop')]),

				E('button', {
					'class': 'cbi-button cbi-button-neutral',
					'title': _('Start existing project containers'),
					'click': job('start', [], _('Start'))
				}, [_('Start')]),

				E('button', {
					'class': 'cbi-button cbi-button-neutral',
					'title': _('Pull the images used by the project'),
					'click': job('pull', [], _('Pull'))
				}, [_('Pull')]),

				E('button', {
					'class': 'cbi-button cbi-button-neutral',
					'title': _('Build the images used by the project'),
					'click': job('build', [], _('Build'))
				}, [_('Build')]),

				E('button', {
					'class': 'cbi-button cbi-button-negative stop',
					'title': _('Stop and remove containers and networks'),
					'click': job('down', [ '--remove-orphans' ], _('Down'))
				}, [_('Down')]),

				E('button', {
					'class': 'cbi-button cbi-button-negative important stop',
					'title': _('Stop and remove containers, networks and volumes'),
					'click': job('down', [ '--volumes', '--remove-orphans' ], _('Down (volumes)'))
				}, [_('Down (volumes)')]),

				E('div', { style: 'width: 20px' }, [' ']),

				E('button', {
					'class': 'cbi-button view',
					'title': _('Validate the compose configuration'),
					'click': () => view.runComposeCommand(
						{ name: name, command: 'config', args: [ '--format', 'json' ] },
						{ title: _('Validate'), showSuccess: true }
					)
				}, [_('Validate')]),

				E('button', {
					'class': 'cbi-button cbi-button-positive edit',
					'title': _('Edit the compose files'),
					'click': () => window.location.href = `${view.dockerman_url}/compose/${encodeURIComponent(name)}`
				}, [dm2.ActionTypes['edit'].i18n]),

				E('div', { style: 'width: 20px' }, [' ']),

				E('button', {
					'class': 'cbi-button cbi-button-negative remove',
					'title': _('Delete the project directory'),
					'click': () => view.handleRemoveProject(project)
				}, [dm2.ActionTypes['remove'].i18n]),
			];

			return E('td', { 'class': 'td middle cbi-section-actions' }, E('div', btns));
		};

		m.data = new m.data.constructor({ project: buildRows(), _opts: {} });

		poll.add(L.bind(() => { refresh(); }, this), 20);

		this.insertOutputFrame(s, m);

		return m.render();
	},

	handleNewProject() {
		const view = this;
		let nameInput, fileInput, contentInput;

		const templateSelect = E('select', { 'class': 'cbi-input-select' },
			Object.entries(COMPOSE_TEMPLATES).map(([key, tpl]) =>
				E('option', { value: key }, [tpl.title])));

		contentInput = E('textarea', {
			'class': 'cbi-input-textarea',
			'rows': 20,
			'style': 'width: 100%; font-family: monospace;'
		}, COMPOSE_TEMPLATES.blank.content);

		templateSelect.addEventListener('change', () => {
			contentInput.value = COMPOSE_TEMPLATES[templateSelect.value]?.content || '';
		});

		return ui.showModal(_('New compose project'), [
			E('div', { 'class': 'cbi-value' }, [
				E('label', { 'class': 'cbi-value-title' }, _('Name')),
				E('div', { 'class': 'cbi-value-field' }, [
					nameInput = E('input', {
						'type': 'text',
						'class': 'cbi-input-text',
						'placeholder': 'myproject',
					})
				])
			]),

			E('div', { 'class': 'cbi-value' }, [
				E('label', { 'class': 'cbi-value-title' }, _('Compose file')),
				E('div', { 'class': 'cbi-value-field' }, [
					fileInput = E('input', {
						'type': 'text',
						'class': 'cbi-input-text',
						'value': 'compose.yaml',
					})
				])
			]),

			E('div', { 'class': 'cbi-value' }, [
				E('label', { 'class': 'cbi-value-title' }, _('Template')),
				E('div', { 'class': 'cbi-value-field' }, [templateSelect])
			]),

			E('div', { 'class': 'cbi-value' }, [
				E('label', { 'class': 'cbi-value-title' }, _('Content')),
				E('div', { 'class': 'cbi-value-field' }, [contentInput])
			]),

			E('div', { 'class': 'right' }, [
				E('button', {
					'class': 'cbi-button',
					'click': ui.hideModal
				}, [_('Cancel')]),
				' ',
				E('button', {
					'class': 'cbi-button cbi-button-positive',
					'click': ui.createHandlerFn(view, () => {
						const name = nameInput.value.trim();
						const file = fileInput.value.trim() || 'compose.yaml';

						if (!name || name === '.' || name === '..' || name.startsWith('.') || /[\/\\]/.test(name)) {
							view.showNotification(_('New compose project'), _('Invalid project name'), 5000, 'error');
							return;
						}

						ui.hideModal();

						return dm2.compose_create({
							name: name,
							file: file,
							content: contentInput.value,
						}).then((res) => {
							if (res?.error) {
								view.showNotification(_('New compose project'), res.error, 7000, 'error');
								return;
							}

							view.showNotification(_('New compose project'), _('Project created'), 4000, 'success');
							window.location.href = `${view.dockerman_url}/compose/${encodeURIComponent(name)}`;
						});
					})
				}, [dm2.ActionTypes['create'].i18n])
			])
		]);
	},

	handleRemoveProject(project) {
		const view = this;

		return ui.showModal(_('Delete project'), [
			E('p', {}, _('Do you really want to delete the project directory %s?').replace('%s', `<code>${project.path}</code>`)),
			E('p', {}, _('Containers of the project are not removed. Use "Down" first if the project is still running.')),
			E('div', { 'class': 'right' }, [
				E('button', {
					'class': 'cbi-button',
					'click': ui.hideModal
				}, [_('Cancel')]),
				' ',
				E('button', {
					'class': 'cbi-button cbi-button-negative important',
					'click': ui.createHandlerFn(view, () => {
						ui.hideModal();

						return dm2.compose_remove({ name: project.name }).then((res) => {
							if (res?.error) {
								view.showNotification(_('Delete project'), res.error, 7000, 'error');
								return;
							}

							view.showNotification(_('Delete project'), _('Project removed'), 4000, 'success');
							window.location.reload();
						});
					})
				}, [dm2.ActionTypes['remove'].i18n])
			])
		]);
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null,
});
