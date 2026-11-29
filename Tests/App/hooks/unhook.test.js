// When text hooks stop on their own, with fake-hooks.swift as the hooks package's helper: closing the Select Hook…
// panel right after Hook, before the game shows up, keeps the helper running; choosing another captured window
// unhooks the game (and, with the panel closed, stops the helper), as does clearing it.
// setup: zsh "$REPO/Tests/App/hooks/make-package.sh"
// settings: {"ocrWindow": {"ownerName": "No Such App", "title": "Game"}}
// env: MACPOPUP_HOOKS_DIRECTORY=$RUN
// mock: MOCK_RUN_FILES=1
// timeout: 60

test('overlay', async () => {
	const connected = () => until('the helper\'s state', async () => {
		const now = await native('debugHooks');
		return now.setup === 'connected' && now;
	});
	const setWindow = async (ocrWindow) =>
		native('setSettings', { json: JSON.stringify({ ...JSON.parse(await native('getSettings')), ocrWindow }) });
	await native('debugHooks', { action: 'start' });
	await connected();

	// The game comes 1 s after the command.
	await native('debugHooks', { action: 'send', command: { cmd: 'hook', pid: 7240, slow: true } });
	await native('debugHooks', { action: 'close' });
	let status = await until('the game hooked', async () => {
		const now = await native('debugHooks');
		return (now.game === 'connected' || !now.running) && now;
	});
	equal([status.running, status.game], [true, 'connected'], 'the panel closed right after Hook: the helper keeps running');

	await setWindow({ ownerName: 'No Such App', title: 'Another' });
	status = await until('the helper stopped', async () => {
		const now = await native('debugHooks');
		return !now.running && now;
	});
	const commands = logLines(await runFile('hooks-commands.jsonl')).map((line) => JSON.parse(line).cmd);
	equal(commands, ['hook', 'unhook'], 'another captured window: the game is unhooked, then the helper stopped');

	await native('debugHooks', { action: 'start' });
	await connected();
	await native('debugHooks', { action: 'send', command: { cmd: 'hook', pid: 7240 } });
	await until('the game hooked again', async () => (await native('debugHooks')).game === 'connected');
	await setWindow(null);
	status = await until('the game unhooked', async () => {
		const now = await native('debugHooks');
		return now.game === 'ended' && now;
	});
	equal(status.running, true, 'no captured window: the game is unhooked (the panel open, the helper stays)');
	await native('debugHooks', { action: 'stop' });
});
