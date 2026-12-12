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

return dm2.dv.extend({
	load() {
		return Promise.all([
			dm2.container_list({query: {all: true}}),
			dm2.image_list({query: {all: true}}),
			dm2.network_list({query: {all: true}}),
		]);
	},

	render([containers, images, networks]) {
		/* When the daemon is stopped, keep the page and disable its controls
		   instead of replacing everything with an error message. */
		this.daemonDown = this.isDaemonDown(containers);

		let container_list = this.daemonDown || !Array.isArray(containers?.body) ? [] : containers.body;
		let network_list = this.daemonDown || !Array.isArray(networks?.body) ? [] : networks.body;
		let image_list = this.daemonDown || !Array.isArray(images?.body) ? [] : images.body;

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
				/* The daemon may have stopped between two polls. */
				const down = view.isDaemonDown(containers2);
				image_list = (!down && Array.isArray(images2?.body)) ? images2.body : [];
				container_list = (!down && Array.isArray(containers2?.body)) ? containers2.body : [];
				network_list = (!down && Array.isArray(networks2?.body)) ? networks2.body : [];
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
				
				return m.render();
			}).catch((err) => { console.warn(err) }).finally(() => { pollPending = null });
			return pollPending;
		};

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

		/* Bulk actions operate on the checked rows. Selection lives in
		   view.selectedContainers and is filled by the checkbox column. */
		view.selectedContainers = {};

		conSec.bulkActions = [
			{ label: _('Start'), action: 'start', style: 'positive' },
			{ label: _('Restart'), action: 'restart', style: 'neutral' },
			{ label: _('Stop'), action: 'stop', style: 'neutral' },
			{ label: _('Kill'), action: 'kill', style: 'negative' },
			{ label: _('Remove'), action: 'remove', style: 'negative' },
		];

		conSec.renderBulkActions = function() {
			return E('div', { 'style': 'display:flex; flex-wrap:wrap; gap:6px; align-items:center; margin:8px 0;' }, [
				E('strong', { 'style': 'margin-right:6px;' }, [_('With selected:')]),
				...conSec.bulkActions.map(ba => E('button', {
					'class': `cbi-button cbi-button-${ba.style}`,
					'click': L.bind(() => view.runBulkAction(ba.action), view)
				}, [ba.label]))
			]);
		};

		conSec.renderRowActions = function(sid) {
			const cont = this.map.data.data[sid];
			return view.buildContainerActions(cont);
		}

		o = conSec.option(form.DummyValue, '_selected', '');
		o.width = '1%';

		o = conSec.option(form.DummyValue, 'cid', _('Container'));
		o = conSec.option(form.DummyValue, 'State', _('State'));
		o = conSec.option(form.DummyValue, 'Usage', _('CPU / Memory / Net'));
		o.rawhtml = true;
		o = conSec.option(form.DummyValue, 'Networks', _('Networks'));
		o.rawhtml = true;
		o = conSec.option(form.DummyValue, 'Mounts', _('Mounts'));
		o.rawhtml = true;
		o = conSec.option(form.DummyValue, 'Ports', _('Ports'));
		o.rawhtml = true;
		o = conSec.option(form.DummyValue, 'Command', _('Command'));
		o.width = 200;
		o = conSec.option(form.DummyValue, 'Created', _('Created'));

		/* Live usage polling for the running containers on this page.
		   A getter is used because refresh() replaces container_list. */
		if (!this.daemonDown)
			this.startUsagePolling(() => container_list);

		if (!this.daemonDown)
			poll.add(L.bind(() => { refresh(); }, this), 10);

		this.insertOutputFrame(conSec, m);

		return m.render().then((rendered) => {
			if (this.daemonDown) {
				/* Keep the empty table visible but inert, and explain why. */
				rendered.insertBefore(this.buildDaemonDownBanner(containers), rendered.firstChild);
				this.disableControls(rendered);
				return rendered;
			}

			/* Put the bulk action bar above the table. */
			if (conSec.renderBulkActions && rendered?.firstChild) {
				rendered.insertBefore(conSec.renderBulkActions(), rendered.firstChild);
			}

			/* Restore the usage figures for the freshly built rows. */
			Promise.resolve().then(() => this.repaintUsageCells());

			/* Sizes are expensive; fill them in once the table is visible. */
			Promise.resolve().then(() => this.fillContainerSizes());
			return rendered;
		});

	},

	/**
	 * Start a poll loop that keeps the "CPU / Memory / Net" column of the
	 * container list up to date.
	 *
	 * Each running container is sampled individually because the Docker stats
	 * endpoint is per container. Samples are throttled and skipped while the
	 * previous request is still in flight, so a slow daemon cannot pile up
	 * requests.
	 *
	 * @param {Function} getContainers - returns the containers currently rendered
	 */
	startUsagePolling(getContainers) {
		const view = this;

		this.usageState = this.usageState || {};
		this.usagePending = this.usagePending || false;

		const INTERVAL = 15; // seconds

		const tick = () => {
			if (this.usagePending)
				return Promise.resolve();

			const current = (typeof getContainers === 'function') ? getContainers() : getContainers;
			const running = (Array.isArray(current) ? current : [])
				.filter(c => c?.State === 'running');

			if (!running.length)
				return Promise.resolve();

			this.usagePending = true;

			const jobs = running.map(cont => {
				const state = this.usageState[cont.Id] || {};

				return dm2.container_stats({ id: cont.Id, query: { stream: false, 'one-shot': true } })
					.then((res) => {
						if (res?.code !== 200 || !res.body)
							return;

						const sample = res.body;
						const now = Date.now();

						const cpu = view.calculateCPUUsage(sample, state.lastSample);
						const mem = view.calculateMemoryUsage(sample);
						const net = view.calculateNetworkIO(sample);

						/* Rates need a previous sample; on the first pass we
						   only record the counters and show the totals. */
						let rxRate = null;
						let txRate = null;

						if (state.lastNet && state.lastTime) {
							const elapsed = (now - state.lastTime) / 1000;
							if (elapsed > 0) {
								rxRate = (net.rx - state.lastNet.rx) / elapsed;
								txRate = (net.tx - state.lastNet.tx) / elapsed;
							}
						}

						this.usageState[cont.Id] = {
							lastSample: sample,
							lastNet: net,
							lastTime: now
						};

						view.renderUsageCell(cont.Id, { cpu, mem, net, rxRate, txRate });
					})
					.catch(() => { /* a stopped container simply stops updating */ });
			});

			return Promise.all(jobs).finally(() => { this.usagePending = false; });
		};

		/* Prime the counters so the first visible update already has rates,
		   and register the poll loop exactly once even though render() runs
		   again on every refresh. */
		tick().then(() => {
			if (this.usagePollRegistered)
				return;

			this.usagePollRegistered = true;

			setTimeout(() => {
				tick();
				poll.add(L.bind(tick, this), INTERVAL);
			}, 2000);
		});
	},

	/**
	 * Re-paint the usage cells from the last known samples.
	 *
	 * render() rebuilds the table, so the cells come back empty and have to
	 * be filled again before the next poll tick.
	 */
	repaintUsageCells() {
		const state = this.usageState || {};

		for (const [id, entry] of Object.entries(state)) {
			const cell = document.getElementById(`usage-${id}`);
			if (!cell) continue;

			const sample = entry.lastSample;
			if (!sample) continue;

			this.renderUsageCell(id, {
				cpu: this.calculateCPUUsage(sample, null),
				mem: this.calculateMemoryUsage(sample),
				net: entry.lastNet,
				rxRate: null,
				txRate: null
			});
		}
	},

	/**
	 * Write the usage figures into the row's usage cell.
	 *
	 * @param {string} id - container id
	 * @param {Object} usage - { cpu, mem, net, rxRate, txRate }
	 */
	renderUsageCell(id, usage) {
		const cell = document.getElementById(`usage-${id}`);
		if (!cell) return;

		const lines = [];

		if (usage.cpu)
			lines.push(E('div', {}, [`CPU: ${usage.cpu.percentage.toFixed(2)}%`]));

		if (usage.mem) {
			lines.push(E('div', {}, [
				`MEM: ${this.niceBytes(usage.mem.used)} / ${this.niceBytes(usage.mem.limit)}`,
				E('div', {
					'style': 'height:4px; background:#e0e0e0; border-radius:2px; margin-top:2px;',
					'title': `${usage.mem.percentage.toFixed(1)}%`
				}, [
					E('div', {
						'style': `height:4px; width:${usage.mem.percentage.toFixed(1)}%; background:#2dce89; border-radius:2px;`
					}, [])
				])
			]));
		}

		if (usage.rxRate != null || usage.txRate != null) {
			lines.push(E('div', {}, [
				`↑${this.niceBytes(usage.txRate || 0)}/s ↓${this.niceBytes(usage.rxRate || 0)}/s`
			]));
		} else if (usage.net) {
			lines.push(E('div', {}, [
				`↑${this.niceBytes(usage.net.tx)} ↓${this.niceBytes(usage.net.rx)}`
			]));
		}

		cell.innerHTML = '';
		if (!lines.length) {
			cell.appendChild(E('em', { 'style': 'color:#999;' }, '-'));
			return;
		}

		cell.appendChild(E('div', { 'style': 'font-size:0.85em; font-family:monospace; line-height:1.35;' }, lines));
	},

	/**
	 * Run one action against every selected container.
	 *
	 * The Docker API has no batch endpoint, so the calls are issued one after
	 * another and the outcome is summarised in a single notification.
	 *
	 * @param {string} action - start, restart, stop, kill or remove
	 */
	runBulkAction(action) {
		const view = this;
		const ids = Object.keys(this.selectedContainers || {});

		if (!ids.length) {
			this.showNotification(_('With selected'), _('No container selected'), 4000, 'warning');
			return Promise.resolve();
		}

		const methods = {
			start: dm2.container_start,
			restart: dm2.container_restart,
			stop: dm2.container_stop,
			kill: dm2.container_kill,
			remove: dm2.container_remove,
		};

		const labels = {
			start: _('Start'),
			restart: _('Restart'),
			stop: _('Stop'),
			kill: _('Kill'),
			remove: _('Remove'),
		};

		const method = methods[action];
		if (!method) return Promise.resolve();

		const confirmMessage = _('Apply "%s" to %d container(s)?').format(labels[action], ids.length);

		ui.showModal(labels[action], [
			E('p', {}, confirmMessage),
			E('div', { 'class': 'right' }, [
				E('button', { 'class': 'cbi-button', 'click': () => ui.hideModal() }, [_('Cancel')]),
				' ',
				E('button', {
					'class': `cbi-button cbi-button-${action === 'remove' || action === 'kill' ? 'negative' : 'positive'}`,
					'click': () => {
						ui.hideModal();

						const failures = [];
						let done = 0;

						const next = (idx) => {
							if (idx >= ids.length) {
								if (failures.length) {
									view.showNotification(labels[action],
										_('%d succeeded, %d failed').format(done, failures.length)
											+ ': ' + failures.join('; '),
										8000, 'warning');
								} else {
									view.showNotification(labels[action],
										_('%d succeeded').format(done), 4000, 'success');
								}

								view.selectedContainers = {};
								window.location.reload();
								return;
							}

							const id = ids[idx];

							return method({ id: id, query: action === 'remove' ? { force: false } : {} })
								.then((res) => {
									if (res?.code >= 300)
										failures.push(`${id.substring(0, 12)}: ${res?.body?.message || res.code}`);
									else
										done++;
								})
								.catch((err) => {
									failures.push(`${id.substring(0, 12)}: ${err?.message || err}`);
								})
								.finally(() => next(idx + 1));
						};

						next(0);
					}
				}, [labels[action]])
			])
		]);

		return Promise.resolve();
	},

	/**
	 * Fill the per-container size line from /system/df.
	 *
	 * The daemon walks every layer to answer this, so it is deliberately not
	 * part of the normal page load and failures are silent.
	 */
	fillContainerSizes() {
		const view = this;

		return dm2.docker_df()
			.then((res) => {
				if (res?.code !== 200) return;

				for (const item of (res?.body?.Containers || [])) {
					const el = document.getElementById(`container-size-${(item?.Id || '').substring(0, 12)}`);
					if (!el) continue;

					const rw = item?.SizeRw ?? 0;
					const rootfs = item?.SizeRootFs ?? 0;

					el.textContent = `Size: ${view.niceBytes(rw)} / ${view.niceBytes(rootfs)}`;
					el.title = `${_('Writable layer')}: ${view.niceBytes(rw)}\n`
						+ `${_('Root filesystem (includes image)')}: ${view.niceBytes(rootfs)}`;
				}
			})
			.catch((err) => { console.warn('df failed', err); });
	},

	buildContainerActions(cont, idx) {
		const view = this;
		const isRunning = cont?.State === 'running';
		const isRestarting = cont?.State === 'restarting';
		const isPaused = cont?.State === 'paused';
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
							{showOutput: true, showSuccess: false}
						)
					: (isPaused ? () => view.executeDockerAction(
							dm2.container_unpause,
							{id: cont.Id},
							dm2.Types['container'].sub['unpause'].i18n,
							{showOutput: true, showSuccess: false}
						) : () => view.executeDockerAction(
							dm2.container_start,
							{id: cont.Id},
							dm2.Types['container'].sub['start'].i18n,
							{showOutput: true, showSuccess: false}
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
					{showOutput: true, showSuccess: false}
				)
			}, [dm2.Types['container'].sub['restart'].i18n]),

			E('button', {
				'class': 'cbi-button cbi-button-neutral stop',
				'title': _('Stop this container'),
				'click': () => view.executeDockerAction(
					dm2.container_stop,
					{id: cont.Id},
					dm2.Types['container'].sub['stop'].i18n,
					{showOutput: true, showSuccess: false}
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
					{showOutput: true, showSuccess: false}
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
					{showOutput: true, showSuccess: false}
				)
			}, [dm2.ActionTypes['remove'].i18n]),

			E('button', {
				'class': 'cbi-button cbi-button-negative important remove',
				'title': dm2.ActionTypes['force_remove'].i18n,
				'click': () => view.executeDockerAction(
					dm2.container_remove,
					{id: cont.Id, query: { force: true }},
					_('Force Remove'),
					{showOutput: true, showSuccess: false}
				)
			}, [dm2.ActionTypes['force_remove'].i18n]),
		];

		return E('td', { 
			'class': 'td',
		}, E('div', btns));
	},

	/**
	 * Render the container's bind mounts and volumes as links into the
	 * container file manager.
	 *
	 * @param {Object} cont - container from /containers/json
	 * @returns {Element|string}
	 */
	buildMountLinks(cont) {
		const mounts = Array.isArray(cont?.Mounts) ? cont.Mounts : [];
		if (!mounts.length) return '-';

		const shorten = (path) => {
			if (!path) return '';
			return path.split('/').map(seg =>
				seg.length > 12 ? seg.slice(0, 8) + '…' : seg).join('/');
		};

		const items = mounts.map(mnt => {
			const dest = mnt?.Destination || '';
			const source = mnt?.Source || mnt?.Name || '';

			/* Volumes are not reachable through the container filesystem, so
			   only bind mounts get a clickable link. */
			const label = `${shorten(source)} → ${shorten(dest)}`;

			if (mnt?.Type === 'bind' && dest) {
				return E('div', {}, [
					E('a', {
						'href': `${this.dockerman_url}/container/${cont.Id}/file?path=${encodeURIComponent(dest)}`,
						'title': `${source} → ${dest}`,
						'style': 'white-space:nowrap;'
					}, [label])
				]);
			}

			return E('div', { 'title': `${source} → ${dest}`, 'style': 'color:#666; white-space:nowrap;' }, [label]);
		});

		return E('div', { 'style': 'font-size:0.85em;' }, items);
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

	getContainersTable(containers, image_list, network_list) {
		const data = [];
		const view = this;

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
				/* Size is filled in from /system/df after the table renders. */
				E('div', {
					'id': `container-size-${shortId}`,
					'style': 'font-size: 0.8em; color:#666; font-family:monospace;'
				}, ['']),
			])

			const checkbox = E('input', {
				'type': 'checkbox',
				'style': 'margin:0;',
				'checked': view.selectedContainers[cont.Id] ? 'checked' : null,
				'change': (ev) => {
					if (ev.target.checked)
						view.selectedContainers[cont.Id] = true;
					else
						delete view.selectedContainers[cont.Id];
				}
			});

			// Just push plain data objects without UCI metadata
			data.push({
				...cont,
				_selected: checkbox,
				cid: cid,
				_shortId: (cont?.Id || '').substring(0, 12),
				/* Filled in asynchronously by startUsagePolling(). */
				Usage: E('div', { 'id': `usage-${cont.Id}`, 'style': 'min-width:150px;' },
					[E('em', { 'style': 'color:#999;' }, _('waiting…'))]),
				Networks: this.parseNetworkLinksForContainer(network_list, cont?.NetworkSettings?.Networks || {}, true),
				Mounts: this.buildMountLinks(cont),
				Command: cont.Command ? E('div', { 'style': 'word-break: break-all;' }, String(cont.Command)) : '',
				Created: this.buildTimeString(cont?.Created) || '',
				Ports: this.buildPortLinks(cont.Ports),
			});
		}

		return data;
	},

});
