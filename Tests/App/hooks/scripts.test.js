// Agent's scripts downloaded from their repository on GitHub (Update in Settings → Text Hooks → Agent scripts), into
// the hooks' data folder: the latest commit, with Agent's loader; a second update finds them up to date.
// network
// env: MACPOPUP_HOOKS_DIRECTORY=$RUN
// timeout: 120

test('overlay', async () => {
	let status = await native('debugHooks');
	equal([status.agentScripts, status.scriptsLoader], [null, false], 'no scripts at first');
	status = await native('debugHooks', { action: 'updateScripts' });
	equal(status.scriptsMessage, null, 'they download');
	equal(/^[0-9a-f]{40}$/.test(status.agentScripts ?? ''), true, 'the commit downloaded');
	equal(status.scriptsLoader, true, 'Agent\'s loader is in the scripts folder');
	const commit = status.agentScripts;
	status = await native('debugHooks', { action: 'updateScripts' });
	equal([status.agentScripts, status.scriptsMessage], [commit, 'Already up to date.'], 'a second update finds them up to date');
});
