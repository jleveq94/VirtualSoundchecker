# Working on Virtual Soundchecker

- With every edit a user of the app would notice, add a line under **Next** in `CHANGELOG.md` in the same commit, and keep the title after `## Next:` a short summary of all its lines. Write for the person running sound, not for developers.
- Before a release, rename `## Next: Title` to the version, such as `## 1.1.0: Title`, and add an empty `## Next:` above it. Pushing a tag such as `v1.1.0`, or publishing a release with that tag on GitHub, builds the app and fills in the title, notes and files.
- Never put `[skip ci]` on a commit that might be tagged: GitHub then skips the release build too.
- Keep the bundle id, the `VirtualSoundcheck` target name, the `virtual-soundcheck` Companion id and the `Virtual Soundcheck` settings folder. Existing installs depend on them.
