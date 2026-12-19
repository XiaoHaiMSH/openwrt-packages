'use strict';
'require form';
'require fs';
'require poll';
'require ui';
'require dockerman.common as dm2';

/*
Copyright 2026
Docker manager JS for Luci by Paul Donald <newtwen+github@gmail.com> 
Based on Docker Lua by lisaac <https://github.com/lisaac/luci-app-dockerman>
LICENSE: GPLv2.0
*/

/* API v1.52:

GET /containers/{id}/json: the NetworkSettings no longer returns the deprecated
 Bridge, HairpinMode, LinkLocalIPv6Address, LinkLocalIPv6PrefixLen,
 SecondaryIPAddresses, SecondaryIPv6Addresses, EndpointID, Gateway,
 GlobalIPv6Address, GlobalIPv6PrefixLen, IPAddress, IPPrefixLen, IPv6Gateway,
 and MacAddress fields. These fields were deprecated in API v1.21 (docker
 v1.9.0) but kept around for backward compatibility.

*/

/* Reduce a GET /containers/{id}/stats?one-shot=true answer to what the list needs.
A one-shot answer carries no usable "previous" sample, so CPU and network rates
are computed against the sample taken at the previous poll. */
function sampleStats(raw) {
	const cpu = raw?.cpu_stats || {};
	const t = Date.parse(String(raw?.read || '').replace(/(\.\d{3})\d*Z$/, '$1Z'));
	let rx = 0, tx = 0, hasNet = false;
	for (const nic of Object.values(raw?.networks || {})) {
		rx += nic?.rx_bytes || 0;
		tx += nic?.tx_bytes || 0;
		hasNet = true;
	}

	const mem = raw?.memory_stats || {};
	let memUsed = null;
	if (mem.usage != null) {
		/* docker CLI: cgroup v2 reports inactive_file, cgroup v1 total_inactive_file */
		const cache = mem.stats?.inactive_file ?? mem.stats?.total_inactive_file ?? 0;
		memUsed = Math.max(0, mem.usage - cache);
	}

	return {
		t: isNaN(t) ? Date.now() : t,
		cpuTotal: cpu.cpu_usage?.total_usage,
		cpuSystem: cpu.system_cpu_usage,
		cpus: cpu.online_cpus || cpu.cpu_usage?.percpu_usage?.length || 1,
		rx: hasNet ? rx : null,
		tx: hasNet ? tx : null,
		memUsed: memUsed,
		memLimit: mem.limit || 0,
	};
}

/* combine two samples of one container into display values; null where not computable */
function deriveStats(cur, prev) {
	const out = { cpu: null, memUsed: cur.memUsed, memPct: null, rxRate: null, txRate: null };

	if (cur.memUsed != null && cur.memLimit > 0)
		out.memPct = cur.memUsed / cur.memLimit * 100;

	if (prev && cur.t > prev.t) {
		const dt = (cur.t - prev.t) / 1000;

		if (typeof cur.cpuTotal === 'number' && typeof prev.cpuTotal === 'number' && cur.cpuTotal >= prev.cpuTotal) {
			const cpuDelta = cur.cpuTotal - prev.cpuTotal;
			if (typeof cur.cpuSystem === 'number' && typeof prev.cpuSystem === 'number' && cur.cpuSystem > prev.cpuSystem)
				out.cpu = cpuDelta / (cur.cpuSystem - prev.cpuSystem) * cur.cpus * 100;
			else
				out.cpu = cpuDelta / (dt * 1e9) * 100; // no host counter: share of one core
		}

		if (cur.rx != null && prev.rx != null && cur.rx >= prev.rx && cur.tx >= prev.tx) {
			out.rxRate = (cur.rx - prev.rx) / dt;
			out.txRate = (cur.tx - prev.tx) / dt;
		}
	}

	return out;
}

return dm2.dv.extend({
	load() {
		return Promise.all([
			dm2.container_list({query: {all: true}}).catch(e => ({ code: 500, body: { message: e.message } })),
			dm2.image_list({query: {all: true}}).catch(e => ({ code: 500, body: { message: e.message } })),
			dm2.network_list({query: {all: true}}).catch(e => ({ code: 500, body: { message: e.message } })),
		]);
	},

	render([containers, images, networks]) {
		const offline = containers?.code !== 200;

		let container_list = offline ? [] : containers.body;
		let network_list = offline ? [] : networks.body;
		let image_list = offline ? [] : images.body;

		const view = this;
		let containerTable;


		const m = new form.JSONMap({container: view.getContainersTable(container_list, image_list, network_list), prune: {}},
			_('Docker - Containers'),
			_('This page displays all docker Containers that have been created on the connected docker host.') + '<br />' +
			_('Note: docker provides no container import facility.'));
		m.submit = false;
		m.reset = false;

		let s, o;


		let pollPending = null;
		let conSec = null;
		const calculateTotals = () => {
			return {
				running_total: Array.isArray(container_list) ?
					container_list.filter(c => c?.State === 'running').length : 0,
				paused_total: Array.isArray(container_list) ?
					container_list.filter(c => c?.State === 'paused').length : 0,
				stopped_total: Array.isArray(container_list) ?
					container_list.filter(c => ['exited', 'created'].includes(c?.State)).length : 0
			};
		};

		const refresh = () => {
			if (pollPending) return pollPending;
			pollPending = view.load().then(([containers2, images2, networks2]) => {
				image_list = images2.body;
				container_list = containers2.body;
				network_list = networks2.body;
				m.data = new m.data.constructor({ container: view.getContainersTable(container_list, image_list, network_list), prune: {} });

				const totals = calculateTotals();
				if (conSec) {
					conSec.footer = [
						`${_('Total')} ${container_list.length}`,
						[
							`${_('Running')} ${totals.running_total}`,
							E('br'),
							`${_('Paused')} ${totals.paused_total}`,
							E('br'),
							`${_('Stopped')} ${totals.stopped_total}`,
						],
						'',
						'',
					];
				}
				
				return m.render().then(node => {
					view.updateStats();
					return node;
				});
			}).catch((err) => { console.warn(err) }).finally(() => { pollPending = null });
			return pollPending;
		};

		view._refreshContainers = refresh;

		s = m.section(form.TableSection, 'prune', _('Containers overview'), null);
		s.addremove = false;
		s.anonymous = true;

		/*
		const prune = s.option(form.Button, '_prune', null);
		prune.inputtitle = `${dm2.ActionTypes['prune'].i18n}`;
		prune.inputstyle = 'negative';
		prune.onclick = L.bind(function(section_id, ev) {
			return this.super('handleXHRTransfer', [{
				q_params: {  },
				commandCPath: '/containers/prune',
				commandDPath: '/containers/prune',
				commandTitle: dm2.ActionTypes['prune'].i18n,
				onUpdate: (msg) => {
					try {
						if(msg.error)
							ui.addTimeLimitedNotification(dm2.ActionTypes['prune'].i18n, msg.error, 7000, 'error');

						const output = JSON.stringify(msg, null, 2) + '\n';
						view.insertOutput(output);
					} catch { }
				},
				noFileUpload: true,
			}]);
		}, this);
		*/

		const totals = calculateTotals();
		let running_total = totals.running_total;
		let paused_total = totals.paused_total;
		let stopped_total = totals.stopped_total;

		conSec = m.section(form.TableSection, 'container');
		conSec.anonymous = true;
		conSec.nodescriptions = true;
		conSec.addremove = true;
		conSec.sortable = true;
		conSec.filterrow = true;
		conSec.addbtntitle = `${dm2.ActionTypes['create'].i18n}`;
		conSec.footer = [
			`${_('Total')} ${container_list.length}`,
			[
				`${_('Running')} ${running_total}`,
				E('br'),
				`${_('Paused')} ${paused_total}`,
				E('br'),
				`${_('Stopped')} ${stopped_total}`,
			],
			'',
			'',
		];

		conSec.handleAdd = function(section_id, ev) {
			window.location.href = `${view.dockerman_url}/container_new`;
		};

		conSec.renderRowActions = function(sid) {
			const cont = this.map.data.data[sid];
			return view.buildContainerActions(cont);
		}

		o = conSec.option(form.DummyValue, 'cid', _('Container'));
		o = conSec.option(form.DummyValue, 'State', _('State'));
		o = conSec.option(form.DummyValue, 'Stats', _('Resources'));
		o = conSec.option(form.DummyValue, 'Networks', _('Networks'));
		o.rawhtml = true;
		o = conSec.option(form.DummyValue, 'Ports', _('Ports'));
		o.rawhtml = true;
		o = conSec.option(form.DummyValue, 'Command', _('Command'));
		o.width = 200;
		o = conSec.option(form.DummyValue, 'Created', _('Created'));

		if (!offline)
			poll.add(L.bind(() => { refresh(); }, this), 10);

		this.insertOutputFrame(conSec, m);
		return m.render().then(node => {
			if (offline)
				return view.lockOfflinePage(node, containers?.body?.message);

			/* CPU and network rates need two samples: take them 2 s apart, the poll continues from there */
			setTimeout(() => view.updateStats(), 0);
			setTimeout(() => view.updateStats(), 2000);
			return node;
		});

	},

	buildContainerActions(cont, idx) {
		const view = this;
		const isRunning = cont?.State === 'running';
		const isRestarting = cont?.State === 'restarting';
		const isPaused = cont?.State === 'paused';
		const onSuccess = () => view._refreshContainers?.();
		const btns = [
			E('button', {
				'class': 'cbi-button view',
				'title': dm2.ActionTypes['inspect'].i18n,
				'click': () => view.executeDockerAction(
					dm2.container_inspect,
					{id: cont.Id},
					dm2.ActionTypes['inspect'].i18n,
					{showOutput: true, showSuccess: false}
				)
			}, [dm2.ActionTypes['inspect'].i18n]),

			E('button', {
				'class': 'cbi-button cbi-button-positive edit',
				'title': _('Edit this container'),
				'click': () => window.location.href = `${view.dockerman_url}/container/${cont?.Id}`
			}, [dm2.ActionTypes['edit'].i18n]),

			(() => {
				const icon = isRunning
					? dm2.Types['container'].sub['pause'].i18n
					: (isPaused 
						? dm2.Types['container'].sub['unpause'].i18n
						: dm2.Types['container'].sub['start'].i18n);
				const title = isRunning
					? _('Pause this container')
					: (isPaused ? _('Unpause this container') : _('Start this container'));
				const handler = isRunning
					? () => view.executeDockerAction(
							dm2.container_pause,
							{id: cont.Id},
							dm2.Types['container'].sub['pause'].i18n,
							{showOutput: true, showSuccess: true, onSuccess, successMessage: dm2.Types['container'].sub['pause'].i18n + _(' completed')}
						)
					: (isPaused ? () => view.executeDockerAction(
							dm2.container_unpause,
							{id: cont.Id},
							dm2.Types['container'].sub['unpause'].i18n,
							{showOutput: true, showSuccess: true, onSuccess, successMessage: dm2.Types['container'].sub['unpause'].i18n + _(' completed')}
						) : () => view.executeDockerAction(
							dm2.container_start,
							{id: cont.Id},
							dm2.Types['container'].sub['start'].i18n,
							{showOutput: true, showSuccess: true, onSuccess, successMessage: dm2.Types['container'].sub['start'].i18n + _(' completed')}
						));
				const btnClass = isRunning ? 'cbi-button cbi-button-neutral' : 'cbi-button cbi-button-positive start';

				return E('button', {
					'class': btnClass,
					'title': title,
					'click': handler,
				}, [icon]);
			})(),

			E('button', {
				'class': 'cbi-button cbi-button-neutral restart',
				'title': _('Restart this container'),
				'click': () => view.executeDockerAction(
					dm2.container_restart,
					{id: cont.Id},
					_('Restart'),
					{showOutput: true, showSuccess: true, onSuccess, successMessage: _('Restart') + _(' completed')}
				)
			}, [dm2.Types['container'].sub['restart'].i18n]),

			E('button', {
				'class': 'cbi-button cbi-button-neutral stop',
				'title': _('Stop this container'),
				'click': () => view.executeDockerAction(
					dm2.container_stop,
					{id: cont.Id},
					dm2.Types['container'].sub['stop'].i18n,
					{showOutput: true, showSuccess: true, onSuccess, successMessage: dm2.Types['container'].sub['stop'].i18n + _(' completed')}
				),
				'disabled' : !(isRunning || isPaused || isRestarting) ? true : null
			}, [dm2.Types['container'].sub['stop'].i18n]),

			E('button', {
				'class': 'cbi-button cbi-button-negative kill',
				'title': _('Kill this container'),
				'click': () => view.executeDockerAction(
					dm2.container_kill,
					{id: cont.Id},
					dm2.Types['container'].sub['kill'].i18n,
					{showOutput: true, showSuccess: true, onSuccess, successMessage: dm2.Types['container'].sub['kill'].i18n + _(' completed')}
				),
				'disabled' : !(isRunning || isPaused || isRestarting) ? true : null
			}, [dm2.Types['container'].sub['kill'].i18n]),

			E('button', {
				'class': 'cbi-button cbi-button-neutral export',
				'title': _('Export this container'),
				'click': () => {
					window.location.href = `${view.dockerman_url}/container/export/${cont.Id}`;
				}
			}, [dm2.Types['container'].sub['export'].i18n]),

			E('div', {
				'style': 'width: 20px',
				// Some safety margin for mis-clicks
			}, [' ']),

			E('button', {
				'class': 'cbi-button cbi-button-negative remove',
				'title': dm2.ActionTypes['remove'].i18n,
				'click': () => view.executeDockerAction(
					dm2.container_remove,
					{id: cont.Id, query: { force: false }},
					dm2.ActionTypes['remove'].i18n,
					{showOutput: true, showSuccess: true, onSuccess, successMessage: dm2.ActionTypes['remove'].i18n + _(' completed')}
				)
			}, [dm2.ActionTypes['remove'].i18n]),

			E('button', {
				'class': 'cbi-button cbi-button-negative important remove',
				'title': dm2.ActionTypes['force_remove'].i18n,
				'click': () => view.executeDockerAction(
					dm2.container_remove,
					{id: cont.Id, query: { force: true }},
					_('Force Remove'),
					{showOutput: true, showSuccess: true, onSuccess, successMessage: _('Force Remove') + _(' completed')}
				)
			}, [dm2.ActionTypes['force_remove'].i18n]),
		];

		return E('td', { 
			'class': 'td',
		}, E('div', btns));
	},

	buildPortLinks(ports) {
		// cont.Ports[] from GET /containers/json — flat array.
		// Published ports have {IP, PrivatePort, PublicPort, Type}.
		// Exposed-only ports omit IP and PublicPort: {PrivatePort, Type}.
		if (!Array.isArray(ports) || ports.length === 0) return '';

		const LOCAL_IPS = new Set(['0.0.0.0', '::']);

		// Sort: published (has PublicPort) before exposed-only, then by PrivatePort
		const sorted = [...ports].sort((a, b) => {
			const aHasPub = a.PublicPort ? 1 : 0;
			const bHasPub = b.PublicPort ? 1 : 0;
			if (aHasPub !== bHasPub) return bHasPub - aHasPub;
			return (a.PrivatePort || 0) - (b.PrivatePort || 0);
		});

		const lines = sorted.map(p => {
			const ip   = p.IP || '';
			const pub  = p.PublicPort || '';
			const priv = p.PrivatePort || '';
			const type = p.Type || '';

			const isIPv6    = ip.includes(':');
			const isLocal   = LOCAL_IPS.has(ip);
			const displayIp = isIPv6 ? `[${ip}]` : ip;

			let label;
			if (pub && ip)  label = `${displayIp}:${pub}->${priv}/${type}`;
			else if (pub)   label = `${pub}->${priv}/${type}`;
			else            label = `${priv}/${type}`;

			// Clickable link for published TCP ports only
			if (type === 'tcp' && pub) {
				const host = isLocal ? window.location.hostname : displayIp;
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
		});

		return E('div', {}, lines);
	},

	handleSave: null,
	handleSaveApply: null,
	handleReset: null,

	/* the text lines of the "Resources" cell of one container */
	buildStatsLines(id) {
		const st = this._stats?.get(id)?.shown;
		const dash = '-';
		if (!st)
			return [`CPU: ${dash}`, `MEM: ${dash}`, `NET: ${dash}`];

		const cpu = st.cpu != null ? `${st.cpu.toFixed(1)}%` : dash;
		const mem = st.memUsed != null
			? '%1024.1mB'.format(st.memUsed) + (st.memPct != null ? ` (${st.memPct.toFixed(1)}%)` : '')
			: dash;
		const net = st.rxRate != null
			? `↓ ${'%1024.1mB/s'.format(st.rxRate)}  ↑ ${'%1024.1mB/s'.format(st.txRate)}`
			: dash;

		return [`CPU: ${cpu}`, `MEM: ${mem}`, `NET: ${net}`];
	},

	/* a running container gets a cell that updateStats() fills in place, others stay empty */
	buildStatsCell(cont) {
		if (cont?.State !== 'running')
			return '';

		const cell = E('div', {
			'style': 'font-size: 0.85em; line-height: 1.5; white-space: nowrap;'
		}, this.buildStatsLines(cont.Id).map(line => E('div', {}, line)));

		this._statsCells.set(cont.Id, cell);
		return cell;
	},

	paintStats(id) {
		const cell = this._statsCells?.get(id);
		if (!cell)
			return;
		while (cell.firstChild)
			cell.removeChild(cell.firstChild);
		for (const line of this.buildStatsLines(id))
			cell.appendChild(E('div', {}, line));
	},

	/* sample every running container (a few at a time) and update the cells in place */
	updateStats() {
		if (this._statsBusy)
			return Promise.resolve();

		const running = (this._containerList || []).filter(c => c?.State === 'running').map(c => c.Id);

		for (const id of [...this._stats.keys()])
			if (!running.includes(id))
				this._stats.delete(id);

		if (!running.length)
			return Promise.resolve();

		this._statsBusy = true;
		const queue = running.slice();

		const worker = async () => {
			while (queue.length) {
				const id = queue.shift();
				try {
					const res = await dm2.container_stats({ id: id, query: { 'stream': false, 'one-shot': true } });
					if (res?.code === 200 && res.body && typeof res.body === 'object') {
						const sample = sampleStats(res.body);
						const prev = this._stats.get(id)?.sample;
						this._stats.set(id, { sample: sample, shown: deriveStats(sample, prev) });
					}
				} catch (e) {
					/* the container may have stopped meanwhile: keep the last values */
				}
				this.paintStats(id);
			}
		};

		const workers = [];
		for (let n = 0; n < Math.min(4, running.length); n++)
			workers.push(worker());

		return Promise.all(workers).finally(() => { this._statsBusy = false; });
	},

	getContainersTable(containers, image_list, network_list) {
		const data = [];

		this._containerList = Array.isArray(containers) ? containers : [];
		this._stats = this._stats || new Map();
		this._statsCells = new Map();

		for (const cont of Array.isArray(containers) ? containers : []) {

			// build Container ID: xxxxxxx image: xxxx
			const names = Array.isArray(cont?.Names) ? cont.Names : [];
			const cleanedNames = names
				.map(n => (typeof n === 'string' ? n.substring(1) : ''))
				.filter(Boolean)
				.join(', ');
			const statusColorName = this.wrapStatusText(cleanedNames, cont.State, 'font-weight:600;');
			const imageName = this.getImageFirstTag(image_list, cont.ImageID);
			const shortId = (cont?.Id || '').substring(0, 12);

			const cid = E('div', {}, [
					E('a', { href: `container/${cont.Id}`, title: dm2.ActionTypes['edit'].i18n }, [
						statusColorName,
						E('div', { 'style': 'font-size: 0.9em; font-family: monospace; ' }, [`ID: ${shortId}`]),
					]),
				E('div', { 'style': 'font-size: 0.85em;' }, [`${dm2.Types['image'].i18n}: ${imageName}`]),
			])

			// Just push plain data objects without UCI metadata
			data.push({
				...cont,
				cid: cid,
				_shortId: (cont?.Id || '').substring(0, 12),
				Networks: this.parseNetworkLinksForContainer(network_list, cont?.NetworkSettings?.Networks || {}, true),
				Command: cont.Command ? E('div', { 'style': 'word-break: break-all;' }, String(cont.Command)) : '',
				Created: this.buildTimeString(cont?.Created) || '',
				Stats: this.buildStatsCell(cont),
				Ports: this.buildPortLinks(cont.Ports),
			});
		}

		return data;
	},

});
