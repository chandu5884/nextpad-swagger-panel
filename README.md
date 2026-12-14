# Swagger Panel for Nextpad++ (macOS)

A [Nextpad++](https://github.com/nextpad-plus-plus) plugin that shows the open Swagger 2.0 / OpenAPI 3.x file (YAML or JSON) as interactive Swagger UI in a docked side panel.

- Live preview: updates as you type, keeping open endpoints, scroll position and authorization
- **Source** button on each endpoint: jumps to its line in the editor
- Lists common mistakes and syntax errors with their line numbers; click one to go to it
- **Try it out** works with servers that don't allow cross-origin (CORS) requests
- Specs split across files (`$ref: ./schemas/user.yaml`) work, and update when those files are saved
- Follows light and dark mode
- Works offline: Swagger UI and js-yaml are bundled
- Universal binary (Apple Silicon + Intel), macOS 11+

## Download

**[⬇ Download NppSwaggerPanel.zip](https://github.com/chandu5884/nextpad-swagger-panel/releases/latest/download/NppSwaggerPanel.zip)** (latest version)

All versions: [Releases page](https://github.com/chandu5884/nextpad-swagger-panel/releases)

## Install

### Option A: one command (Terminal)

Downloads the latest version and installs it, then restart Nextpad++:

```bash
cd /tmp && curl -fL -o NppSwaggerPanel.zip https://github.com/chandu5884/nextpad-swagger-panel/releases/latest/download/NppSwaggerPanel.zip && rm -rf ~/Library/Application\ Support/Nextpad++/plugins/NppSwaggerPanel && unzip -oq NppSwaggerPanel.zip -d ~/Library/Application\ Support/Nextpad++/plugins/ && xattr -dr com.apple.quarantine ~/Library/Application\ Support/Nextpad++/plugins/NppSwaggerPanel
```

### Option B: by hand

1. Download `NppSwaggerPanel.zip` using the link above and unzip it.
2. Copy the `NppSwaggerPanel` folder (the `.dylib` plus its `resources` folder) into:
   `~/Library/Application Support/Nextpad++/plugins/`
3. macOS blocks plugins downloaded from the internet, so clear the quarantine flag:
   ```bash
   xattr -dr com.apple.quarantine ~/Library/Application\ Support/Nextpad++/plugins/NppSwaggerPanel
   ```
4. Restart Nextpad++.

## Use

Open a spec, then press the `{}` toolbar button, or use **Plugins → Swagger Panel → Toggle Swagger Panel** (Ctrl+Alt+Shift+W). With the Tahoe toolbar style, Nextpad++ may not show the button until you add it to the toolbar's Plugins group in its settings. If the panel is open when you quit, it reopens next time (Nextpad++ 1.1.0 or later).

Good to know:

- Referenced files must be in the same Git repository as the spec or, outside a repository, in the spec's folder or below it.
- Nextpad++ only allows plain `http://` for servers on your own Mac (`localhost`). Other servers need `https://`.
- "Try it out" needs a full server address in the spec, for example `http://localhost:8080`.
- OAuth sign-in windows are not supported; paste a token instead.
- The list of problems covers common mistakes. It is not a full schema validation.

## Build from source

Requires Xcode command line tools.

```bash
./build.sh
```

This produces `build/NppSwaggerPanel/` and `build/NppSwaggerPanel.zip`. The version number is set in `CMakeLists.txt`.

To run the tests, which load the built plugin in a stand-in for Nextpad++ (needs Node 18+ and Python 3). Set `LIVE=1` to also send a request to a public API:

```bash
tests/run.sh
```

## Credits

- [Swagger UI](https://github.com/swagger-api/swagger-ui) 5.36.0 (Apache-2.0)
- [js-yaml](https://github.com/nodeca/js-yaml) 4.3.2 (MIT)
- Plugin API headers from [nextpad-plus-plus-macos](https://github.com/nextpad-plus-plus/nextpad-plus-plus-macos); Scintilla headers (Scintilla license)

## Security

See [SECURITY.md](SECURITY.md): the plugin only connects to addresses in the spec you open, and stores nothing.

## License

MIT, see [LICENSE](LICENSE). Bundled Swagger UI is Apache-2.0 and js-yaml is MIT; see [licenses](licenses).
