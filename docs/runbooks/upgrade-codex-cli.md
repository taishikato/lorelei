# Upgrade the Codex CLI

The App Server protocol has no version guarantee, so check it after each upgrade.

1. Run `./scripts/update-appserver-schema.sh`.
	It writes the installed CLI's schema to `docs/appserver-schema/`, and its version to `docs/appserver-schema/CODEX_VERSION`.
2. Compare `git diff docs/appserver-schema` with `Lorelei/CodexAppServerProtocol.swift`.
	Look at the requests Lorelei sends, the approval requests it answers, and the `dynamicTools` field of `thread/start`.
3. Check the texts that `CodexAppServerSessionStore.saysThreadIsGone` matches.
	They are error messages, not part of the schema, and a changed text would stop Lorelei from replacing a thread that is gone.
4. Run the tests, then run one command by hand in a debug build ([debug a build](debug-a-build.md)).
	The tests use a fake transport, so they cannot see a protocol change or a model that Codex no longer accepts.
