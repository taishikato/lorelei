# Release a version

`scripts/release.sh` builds, signs and notarizes the app.
It does not bump the version, tag, or publish.

## Before the first release on a Mac

1. Install the Developer ID Application certificate for the team in the login keychain.
2. Store the notary credentials as the keychain profile `lorelei-notary`:

	```bash
	xcrun notarytool store-credentials lorelei-notary --team-id <team-id> --apple-id <apple-id> --password <app-specific-password>
	```

The script checks both before it builds, and it names the team in its error message.

## Release

1. Set `MARKETING_VERSION` in the Xcode project to the new version, for every target, and merge the change.
2. Check out the merged commit, and run `./scripts/release.sh` from the repository root.
	It ends with `Release artifacts:` and the paths of `dist/Lorelei-<version>.dmg` and `dist/Lorelei-<version>.zip`.
3. From the same commit, create the tag and the release, with both files:

	```bash
	gh release create v<version> dist/Lorelei-<version>.dmg dist/Lorelei-<version>.zip --title 'Lorelei v<version>' --target "$(git rev-parse HEAD)"
	```

**Check for Updates** compares the tag of the latest release with the app's version, so the tag must be the version, with a leading `v` by convention.

## Check the result on another Mac

Open the DMG, drag Lorelei to Applications, and run:

```bash
spctl -a -vv /Applications/Lorelei.app
```

The output includes `accepted` and `source=Notarized Developer ID`.
