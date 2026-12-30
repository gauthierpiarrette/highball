# Contributing

**Ran a game?** That's the most valuable contribution: `highball report <bottle> "<title>" --rating N`
opens a pre-filled issue on [highball-db](https://github.com/gauthierpiarrette/highball-db). Chip, macOS,
engine and renderer are captured automatically.

**Recipes** (install/config knowledge) are CC0 data in highball-db — PR with the CLI output attached.
Every recipe carries `lastVerified` so stale data is visible rather than silently wrong.

To choose a graphics mode for one game, set the optional `gameRenderer` field at the top
level of a `"kind": "game"` recipe. Match the recipe's `id` to the game's database row.
Choose a mode the target engine supports (`dxmt`, `d3dmetal`, `dxvk`, `vkd3d`, or `wined3d`).

The recipe overrides the environment's default for this game only. A one-time launch
choice, **Mode for this game** or the program's own mode takes precedence. Once the fix
has been applied, Play picks up changes to `gameRenderer` on the next launch.
Removing the field clears the recipe's choice.

Highball ignores `gameRenderer` when the game's database row has `"nativeVulkan": true`.
These games use Vulkan directly, so they don't need a Direct3D translation layer.

The existing top-level `renderer` suggests a bottle default. Highball rejects a recipe
that combines `gameRenderer` with a `renderer` step because that step changes the entire
environment. Older clients ignore `gameRenderer`.

**Code**: `swift build && swift test` is the whole loop; `Scripts/make-app.sh debug` builds the app
bundle. `Scripts/dev.sh` rebuilds that bundle and reopens it when a Swift file changes, and reopens
it when a file in the sibling highball-db checkout changes. Ctrl+C stops the app. Steam keeps running.
Match the style around you. Interface text is English; a French line in `L10n.swift` is
welcome but optional, English shows until someone adds it. By contributing you license your work
under GPL-3.0 (code) or CC0 (data).

Everyone here follows the [code of conduct](CODE_OF_CONDUCT.md).

**Automated verification** (`highball verify`): tests only games *you already installed*, one at a
time, exactly as a player launching them would — via Steam's own documented `-applaunch` flag. It
never touches the store, never installs anything, and skips anti-cheat titles by default. Keep it
that way: batch auto-installing or store automation is out of scope by policy, not oversight.

**Engines**: manifest PRs bumping pinned SHA-256s, with a note on what you verified. Highball never
hosts binaries and never carries Wine patches — that's a design rule, not a preference.
Follow the [engine contract](docs/engine-manifest.md) and validate manifests against the
repository's [v0 schema](schemas/engine-manifest-v0.schema.json). Publish a new engine ID when
changing the assembly; the installer permits replacing an ID for repairs.
