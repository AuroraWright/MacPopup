// A hooks package already imported whose protocol this MacPopup doesn't speak (one kept from an older MacPopup, say),
// with fake-hooks.swift as its helper: it isn't started, and the panel's problem says why.
// setup: zsh "$REPO/Tests/App/hooks/make-package.sh" && print '{"protocol": 0, "version": "old"}' > "$RUN/Hooks/manifest.json"
// env: MACPOPUP_HOOKS_DIRECTORY=$RUN
// mock: MOCK_RUN_FILES=1
// timeout: 30

test('overlay', async () => {
	const status = await native('debugHooks', { action: 'start' });
	equal([status.running, status.problem],
		[false, 'This hooks package is too old for this version of MacPopup. Import a newer package.'],
		'a package of an older protocol isn\'t started');
	equal(await runFile('hooks-arguments.json'), '', 'its helper never ran');
});
