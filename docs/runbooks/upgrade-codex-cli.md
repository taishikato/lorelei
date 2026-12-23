# Upgrade the Codex CLI

The App Server protocol has no version guarantee, so check it after each upgrade.

1. Run `./scripts/update-appserver-schema.sh`.
	It uses the `codex` on `PATH`, while Lorelei prefers the one inside the ChatGPT or Codex app (`SPEC.md` 7).
	Put that one first on `PATH` when the two versions differ.
	It writes the installed CLI's schema to `docs/appserver-schema/`, and its version to `docs/appserver-schema/CODEX_VERSION`.
2. Compare `git diff docs/appserver-schema` with `Lorelei/CodexAppServerProtocol.swift`.
	Look at the requests Lorelei sends and the approval requests it answers.
3. Check `dynamicTools` separately, because the snapshot leaves out experimental fields:

	```bash
	codex app-server generate-json-schema --experimental --out <temporary-folder>
	```

	Read the field in `v2/ThreadStartParams.json` in that folder.
4. Check the texts that `CodexAppServerSessionStore.saysThreadIsGone` matches.
	They are error messages, not part of the schema, and a changed text would stop Lorelei from replacing a thread that is gone.
5. Run the tests, then run one command by hand in a debug build ([debug a build](debug-a-build.md)).
	The tests use a fake transport, so they cannot see a protocol change or a model that Codex no longer accepts.
