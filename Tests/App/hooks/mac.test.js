// Text hooks for an app on this Mac (Agent's scripts), with fake-hooks.swift as the hooks package's helper: MacPopup
// starts it with --mac and the chosen scripts folder (Settings → Text Hooks → Agent scripts), gets the app and its
// scripts (the one chosen before remembered), and the page shows the line of the script hooked, after the wait for
// macOS's Developer Tools Access (in the menu bar's status line too).
// setup: zsh "$REPO/Tests/App/hooks/make-package.sh"
// settings: {"hooksAgentScripts": "/Users/Shared/Agent scripts"}
// env: MACPOPUP_HOOKS_DIRECTORY=$RUN
// mock: MOCK_RUN_FILES=1
// timeout: 60

test('overlay', async () => {
	let status = await native('debugHooks', { action: 'mac', pid: 4242 });
	equal([status.running, status.problem], [true, null], 'the helper starts (running, problem)');
	status = await until('the helper\'s state', async () => {
		const now = await native('debugHooks');
		return now.setup === 'connected' && now;
	});
	const args = JSON.parse(await runFile('hooks-arguments.json'));
	equal(args.slice(args.indexOf('--mac')), ['--mac', '4242', '--scripts', '/Users/Shared/Agent scripts'],
		'the helper is started for the app, with the scripts folder chosen');
	equal(args.includes('--vm') || args.includes('--manual'), false, 'and not for the VM');
	equal([status.mac?.name, status.mac?.script], ['Test Game', 'Game_B.js'], 'the app, with the script chosen before');
	equal(status.scripts, ['Game_A.js', 'Game_B.js'], 'the scripts');

	await native('debugHooks', { action: 'send', command: { cmd: 'hook', mode: 'agent', script: 'Game_B.js' } });
	status = await until('the wait for Developer Tools Access', async () => {
		const now = await native('debugHooks');
		return now.game === 'attaching' && now.approval && now;
	});
	expect(true, 'it waits for Developer Tools Access');
	// (Asked for after attaching started: the status line follows the flag too.)
	equal(status.status, 'Hooks: Test Game (Agent) waiting for Developer Tools Access', 'the menu bar\'s status line says so');
	await lineWith('「エージェントの台詞です。」');
	expect(true, 'the script\'s line is in the text box');
	status = await native('debugHooks');
	equal([status.game, status.status], ['connected', 'Hooks: Test Game (Agent) hooked'], 'the app is hooked (state, status line)');
	const commands = logLines(await runFile('hooks-commands.jsonl')).map((line) => JSON.parse(line));
	equal(commands, [{ cmd: 'hook', mode: 'agent', script: 'Game_B.js' }], 'the command the helper got');

	status = await native('debugHooks', { action: 'stop' });
	equal([status.running, status.game], [false, null], 'the helper is stopped (running, game)');
});
