// An Agent script on a Windows program (Text hooks, TextHooks.swift), with fake-hooks.swift as the hooks package's
// helper: the program hooked with a script instead of LunaHook, its line in the text box, its options (libUI.js) as the
// helper gives them, and one set from MacPopup.
// setup: zsh "$REPO/Tests/App/hooks/make-package.sh"
// env: MACPOPUP_HOOKS_DIRECTORY=$RUN
// mock: MOCK_RUN_FILES=1
// timeout: 60

test('overlay', async () => {
	await native('debugHooks', { action: 'start' });
	await until('the helper\'s state', async () => (await native('debugHooks')).setup === 'connected');
	await native('debugHooks', { action: 'send', command: { cmd: 'hook', pid: 7240, mode: 'agent', script: 'Game_A.js' } });
	await lineWith('「エージェントで読んだ台詞。」');
	expect(true, 'the script\'s line is in the text box');
	let status = await native('debugHooks');
	equal([status.game, status.mode], ['connected', 'agent'], 'the program is hooked with Agent');
	equal(status.options.map((option) => [option.id, option.value]), [['debateText', true], ['speaker', 'name']], 'the script\'s options');

	await native('debugHooks', { action: 'send', command: { cmd: 'option', id: 'debateText', value: false } });
	status = await until('the option set', async () => {
		const now = await native('debugHooks');
		return now.options[0]?.value === false && now;
	});
	expect(true, 'the option set from MacPopup comes back in the state');
	const commands = logLines(await runFile('hooks-commands.jsonl')).map((line) => JSON.parse(line));
	equal(commands, [{ cmd: 'hook', mode: 'agent', pid: 7240, script: 'Game_A.js' }, { cmd: 'option', id: 'debateText', value: false }],
		'the commands the helper got');

	status = await native('debugHooks', { action: 'stop' });
	equal(status.running, false, 'the helper is stopped');
});
