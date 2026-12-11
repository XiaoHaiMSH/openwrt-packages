#!/usr/bin/env ucode

// Copyright 2026
// Scheduled Compose image updates for luci-app-dockerman
// Licensed to the public under the AGPL-3.0 license.
//
// Started by /etc/init.d/dockerman-compose. Checks every minute whether any
// configured project is due for an update and starts a regular background job.

'use strict';

import * as dc from 'luci.dockerman_compose';

while (true) {
	try {
		dc.run_due_updates();
	}
	catch (e) {
		warn(`compose scheduler: ${e}\n`);
	}

	sleep(60000);
}
