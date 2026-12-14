# Security

## Network

The plugin has no servers of its own: no telemetry, update checks or CDN. Swagger UI and
js-yaml are bundled in `resources/` and loaded from disk. Swagger UI's online validator is
disabled (`validatorUrl: null`).

It connects only to addresses found in the spec that is open:

| What | When | How |
|---|---|---|
| "Try it out" / "Execute" requests | When the user presses the button | Sent by the plugin (`NSURLSession`) |
| External `$ref`s to `http(s)://` addresses | When the spec is shown or the endpoint is opened | Sent by the plugin (`NSURLSession`), GET |
| Images in descriptions | When the spec is shown | Loaded by the web view |
| Links, such as `externalDocs` | When the user clicks one | Opened in the default browser (`http`, `https` and `mailto` only) |

Since 1.1.0, requests are sent by the plugin instead of by the web page, because the page is
subject to CORS and most APIs don't allow it. For these requests:

- only `http` and `https` addresses are accepted, also after a redirect;
- macOS App Transport Security applies, as Nextpad++ configures it: plain `http` only works for this Mac;
- cookies, cache and credentials are neither stored nor taken from the system;
- headers that could carry credentials are removed when a server redirects to another site;
- certificates are checked by macOS as usual.

## Files

- **Reads:** the text of the current document, and the files it refers to with a relative `$ref`.
  Those must be `.yaml`, `.yml` or `.json`, at most 10 MB, and inside the spec's Git repository or,
  outside a repository, the spec's folder. Symbolic links are resolved before this check.
- **Writes:** only a response that the user saves with "Download", where they choose.
- **Uploads:** only files that the user picks in a file field of "Try it out".

## Storage

Nothing is stored. The plugin keeps no settings. Values typed into Swagger UI (such as API
keys under "Authorize") exist only in memory, separately for each document, and are dropped when
its tab is closed or Nextpad++ quits. The web view uses a non-persistent data store.

## Execution

No external programs are run. A spec is untrusted input: Swagger UI sanitizes descriptions, and
the page's Content Security Policy blocks inline scripts and any direct connection from the page.
The page can ask the plugin for three things only: send a request, read a referenced file, and
move the editor's caret to a line.

## Reporting

Please report security issues by opening an issue at
https://github.com/chandu5884/nextpad-swagger-panel/issues.
