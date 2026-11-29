// LunaHook's hook codes, with the real hooks package's helper (built by scripts/build-hooks.sh) and
// hook-codes-driver.py as MacPopupHooks.exe in Windows (manual setup): a hook code inserted is kept for the game, its
// threads are listed; removing it has Windows' helper remove its hooks from the game (removeHookCode), drops its
// threads from the list and the selection (one not seen in this run too: kept from an earlier one), and forgets it
// (games.json, which the driver checks). With Settings → General → Debug on, the helper's log goes to the Debug log.
// setup: zsh "$REPO/Tests/App/hooks/real-package.sh"
// settings: {"hooksManualSetup": true, "ocrShowBoxes": true}
// env: MACPOPUP_HOOKS_DIRECTORY=$RUN
// driver: python3 -I "$REPO/Tests/App/hooks/hook-codes-driver.py"
// mock: MOCK_RUN_FILES=1
// timeout: 90

const code = 'HV-24:-6C@A8564:phantom.exe';

test('overlay', async () => {
	await native('debugHooks', { action: 'start' });
	await until('the Windows helper connected', async () => {
		const now = await native('debugHooks');
		return now.setup === 'connected' && now.programs.length > 0;
	}, 30000);

	await native('debugHooks', { action: 'send', command: { cmd: 'hook', pid: 7240 } });
	await until('LunaHook connected to the game', async () => (await native('debugHooks')).game === 'connected');

	await native('debugHooks', { action: 'send', command: { cmd: 'hookCode', code } });
	let status = await until('the hook code\'s threads', async () => {
		const now = await native('debugHooks');
		return now.threads.length === 2 && now;
	});
	equal(status.hookCodes, [code], 'the hook code is kept for the game');
	const keys = status.threads.map((thread) => thread.key);
	equal(keys, [`${code} ctx=9c320 ctx2=30`, `${code} ctx=9c320 ctx2=31`], 'its threads, by context');

	await native('debugHooks', { action: 'send', command: { cmd: 'select', threads: [keys[0], `${code} ctx=9c320 ctx2=2c`] } });
	await until('the thread selected', async () => (await native('debugHooks')).threads[0]?.order === 0);

	await native('debugHooks', { action: 'send', command: { cmd: 'removeHookCode', code } });
	await driverSaid('DRIVER removeHookCode');
	expect(true, 'Windows\' helper is asked to remove its hooks from the game');
	status = await until('the hook code removed', async () => {
		const now = await native('debugHooks');
		return now.hookCodes.length === 0 && now;
	});
	equal([status.threads, status.game], [[], 'connected'], 'its threads are gone, the game stays hooked');
	await driverSaid('DRIVER games.json checked');
	expect(true, 'and it\'s forgotten for the game (the driver checked games.json)');
	const logged = (await debugRecords()).filter((record) => record.type === 'log').map((record) => record.message);
	expect(logged.includes('[hooks] LunaHook connected to pid 7240'), 'the helper\'s log is in the Debug log');
	await native('debugHooks', { action: 'stop' });
});
